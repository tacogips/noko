//! Non-forcing push of exactly the commit the preceding commit step created.
use super::{
    LocalGitGrant, allowed, git_command, render_templates, transport_admission::Transport,
};
use crate::builtin_execution::git_commit::Authority;
use noko_adapter::{
    git_transport_port::GitTransportDispatchAuthority, workflow_plugin::owned::GitTransportPort,
};
use noko_gitexec::{ConfigBinding, RepositoryLayout};
use noko_session::{
    AdapterError, AdapterFuture, GitAttemptRecord, GitDisposition, GitFinalizationReceipt,
    GitFinalizeOutcome, GitRoute, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest,
};
use noko_store_sqlite::SqliteStore;
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

#[cfg(test)]
type BeforePushHook = (std::path::PathBuf, Box<dyn Fn() + Send>);
#[cfg(test)]
static BEFORE_PUSH_HOOK: std::sync::Mutex<Option<BeforePushHook>> = std::sync::Mutex::new(None);

pub(super) struct LocalPushPort {
    pub(super) authority: Arc<Authority>,
    pub(super) store: Arc<SqliteStore>,
    pub(super) owner: String,
    pub(super) grant: LocalGitGrant,
}

fn hex(bytes: &[u8]) -> String {
    digest(&SHA256, bytes)
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

fn capability_value_digest(mut value: Value) -> Result<String, AdapterError> {
    value.sort_all_objects();
    serde_json::to_vec(&value)
        .map(|bytes| hex(&bytes))
        .map_err(|_| AdapterError("Git transport unavailable".into()))
}

fn outcome(disposition: GitDisposition) -> GitFinalizeOutcome {
    GitFinalizeOutcome {
        output: json!({}),
        disposition,
    }
}

/// A remote reached over the network. Local paths and `file:` URLs are refused.
fn network_remote(url: &str) -> bool {
    if let Some((scheme, rest)) = url.split_once("://") {
        // A credential in an HTTPS URL would reach the argument vector.
        let userinfo = rest.split('/').next().is_some_and(|a| a.contains('@'));
        return scheme == "ssh" || (scheme == "https" && !userinfo);
    }
    // The scp form `[user@]host:path`; `helper::address` runs a remote helper.
    url.split_once(':').is_some_and(|(host, path)| {
        host.len() > 1
            && !path.starts_with(':')
            && !host.contains('/')
            && !host.starts_with(['-', '.'])
    })
}

struct Target {
    remote: String,
    url: String,
    merge: String,
    transport: Transport,
}

enum Push {
    Pushed(Target, &'static str),
    /// Nothing was sent to the remote; the transport refusal says why.
    Refused(Option<String>),
    /// The remote may have changed.
    Unknown,
}

impl LocalPushPort {
    async fn git(&self, arguments: &[&str], cancel: &CancellationToken) -> Option<String> {
        self.git_with(self.grant.push_environment(), arguments, cancel)
            .await
    }

    /// Run a command that reaches the remote through the admitted transport.
    async fn remote_git(
        &self,
        transport: &Transport,
        arguments: &[&str],
        cancel: &CancellationToken,
    ) -> Option<String> {
        let arguments: Vec<_> = transport
            .arguments
            .iter()
            .map(String::as_str)
            .chain(arguments.iter().copied())
            .collect();
        self.git_with(transport.environment.clone(), &arguments, cancel)
            .await
    }

    async fn git_with(
        &self,
        environment: Vec<(String, String)>,
        arguments: &[&str],
        cancel: &CancellationToken,
    ) -> Option<String> {
        let mut spec = git_command(&self.grant.git_path, &self.grant.repository, arguments);
        spec.env.extend(environment);
        let result = self.grant.live.run(spec, cancel.clone()).await?;
        if result.exit_code != 0 || result.signaled || result.truncated {
            return None;
        }
        Some(String::from_utf8(result.stdout).ok()?.trim_end().to_owned())
    }

    async fn tip(&self, target: &Target, cancel: &CancellationToken) -> Option<Option<String>> {
        let listing = self
            .remote_git(
                &target.transport,
                &["ls-remote", "--", &target.url, &target.merge],
                cancel,
            )
            .await?;
        Some(listing.lines().find_map(|line| {
            let (hash, name) = line.split_once('\t')?;
            (name == target.merge).then(|| hash.to_owned())
        }))
    }

    async fn push(
        &self,
        head: &str,
        branch: &str,
        record: &GitAttemptRecord,
        cancel: &CancellationToken,
    ) -> Push {
        let grant = &self.grant;
        if grant.git.require_current().is_err()
            || RepositoryLayout::admit(&grant.repository, &grant.common_dir)
                .and_then(|layout| ConfigBinding::admit(&layout).map(|_| ()))
                .is_err()
        {
            return Push::Refused(None);
        }
        if self.git(&["rev-parse", "HEAD"], cancel).await.as_deref() != Some(head)
            || self
                .git(&["symbolic-ref", "--quiet", "HEAD"], cancel)
                .await
                .as_deref()
                != Some(branch)
        {
            return Push::Refused(None);
        }
        let Some(short) = branch.strip_prefix("refs/heads/") else {
            return Push::Refused(None);
        };
        let remote_key = format!("branch.{short}.remote");
        let merge_key = format!("branch.{short}.merge");
        let Some(remote) = self
            .git(&["config", "--local", "--get", &remote_key], cancel)
            .await
        else {
            return Push::Refused(None);
        };
        let Some(merge) = self
            .git(&["config", "--local", "--get", &merge_key], cancel)
            .await
            .filter(|merge| merge.starts_with("refs/heads/"))
        else {
            return Push::Refused(None);
        };
        let mut url = None;
        for (key, explicit) in [("pushurl", true), ("url", false)] {
            let key = format!("remote.{remote}.{key}");
            if let Some(value) = self
                .git(&["config", "--local", "--get", &key], cancel)
                .await
            {
                url = Some(grant.transport.push_url(&value, explicit));
                break;
            }
        }
        let Some(url) = url.filter(|url| {
            !url.starts_with('-') && (network_remote(url) || grant.allow_local_remotes)
        }) else {
            return Push::Refused(None);
        };
        let transport = match grant.admit_transport(&url, cancel).await {
            Ok(transport) => transport,
            Err(reason) => return Push::Refused(Some(reason)),
        };
        let target = Target {
            remote,
            url,
            merge,
            transport,
        };
        let Some(tip) = self.tip(&target, cancel).await else {
            return Push::Refused(None);
        };
        if tip.as_deref() == Some(head) {
            return Push::Pushed(target, "already-pushed");
        }
        // Only the one new commit may be sent, on top of its own parent.
        let parents = self
            .git(&["rev-list", "--parents", "-n", "1", head], cancel)
            .await
            .unwrap_or_default();
        let parents: Vec<_> = parents.split_whitespace().skip(1).collect();
        if parents.len() != 1 || tip.as_deref() != Some(parents[0]) {
            return Push::Refused(None);
        }
        // No `--force`, no `+` refspec: the remote rejects anything but a
        // fast-forward.
        let refspec = format!("{head}:{}", target.merge);
        #[cfg(test)]
        if let Ok(hook) = BEFORE_PUSH_HOOK.lock()
            && let Some((repository, callback)) = hook.as_ref()
            && repository == &grant.repository
        {
            callback();
        }
        if cancel.is_cancelled()
            || !noko_adapter::git_commit_host::GitCommitAuthority::recheck_before_mutation(
                &*self.authority,
                record,
            )
        {
            return Push::Refused(None);
        }
        let sent = self
            .remote_git(
                &target.transport,
                &["push", "--porcelain", "--", &target.url, &refspec],
                cancel,
            )
            .await
            .is_some();
        match self.tip(&target, cancel).await {
            Some(Some(now)) if sent && now == head => Push::Pushed(target, "pushed"),
            Some(now) if !sent && now == tip => Push::Refused(None),
            _ => Push::Unknown,
        }
    }
}

impl GitTransportPort for LocalPushPort {
    fn capability_digest(&self, base: &str) -> Result<String, AdapterError> {
        let value = json!({
            "domain": "noko/git-push-local-v1",
            "base": base,
            "owner": self.owner,
            "repository": self.grant.repository,
            "allowLocalRemotes": self.grant.allow_local_remotes,
        });
        capability_value_digest(value)
    }

    fn finalize<'a>(
        &'a self,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
        record: &'a GitAttemptRecord,
    ) -> AdapterFuture<'a, GitFinalizeOutcome> {
        Box::pin(async move {
            // A first attempt that has not reached the remote had no effect; a
            // later attempt cannot say what an earlier one did.
            let refused = || {
                outcome(if record.ordinal == 1 && record.predecessors.is_empty() {
                    GitDisposition::NoEffect
                } else {
                    GitDisposition::Ambiguous
                })
            };
            let binding = &record.binding;
            let (Some(identity), Some(predecessor)) = (
                context.execution_identity,
                record.commit_predecessor.as_ref(),
            ) else {
                return Ok(refused());
            };
            if request.cancel.is_cancelled()
                || binding.route != GitRoute::Push
                || binding.step_id != context.step_id.as_str()
                || binding.session_id != identity.workflow_execution_id
                || binding.execution_id != identity.step_execution_id
                || record.ordinal != identity.attempt.get()
                || record.predecessors != identity.predecessors
                || !allowed(authored, "allowPush")
                || !self.authority.authorize(request, authored, context, record)
            {
                return Ok(refused());
            }
            let head = predecessor.receipt.candidate.clone();
            let expected = render_templates(
                &self.store,
                &self.owner,
                "noko/git-push",
                authored,
                context,
                &["expectedCommitHashTemplate"],
            );
            if expected
                .as_ref()
                .and_then(|map| map.get("expectedCommitHashTemplate"))
                .and_then(Value::as_str)
                != Some(head.as_str())
            {
                return Ok(refused());
            }
            // Re-verify the claim immediately before the remote mutation.
            if !noko_adapter::git_commit_host::GitCommitAuthority::recheck_before_mutation(
                &*self.authority,
                record,
            ) {
                return Ok(refused());
            }
            let pushed = self
                .push(&head, &predecessor.receipt.branch, record, &request.cancel)
                .await;
            if request.cancel.is_cancelled() {
                return Err(AdapterError(match pushed {
                    Push::Refused(_) => "git push cancelled before anything was sent".into(),
                    Push::Unknown => format!(
                        "git push cancelled; the remote may or may not have received {head}"
                    ),
                    Push::Pushed(..) => {
                        format!("git push cancelled after the remote reached {head}")
                    }
                }));
            }
            let (target, status) = match pushed {
                Push::Pushed(target, status) => (target, status),
                Push::Refused(reason) => {
                    let mut outcome = refused();
                    if let Some(reason) = reason {
                        // The runner reports this as the step's failure reason.
                        outcome.output = json!({"refusal": reason});
                    }
                    return Ok(outcome);
                }
                Push::Unknown => return Ok(outcome(GitDisposition::Ambiguous)),
            };
            let key = hex(format!(
                "{}\n{}\n{head}\n{}",
                binding.session_id, binding.execution_id, target.merge
            )
            .as_bytes());
            let receipt = GitFinalizationReceipt {
                route: GitRoute::Push,
                journal_digest: hex(format!("{key}\n{}", target.url).as_bytes()),
                journal_key: key,
                operation_token: uuid::Uuid::new_v4().simple().to_string(),
                candidate: head.clone(),
                branch: target.merge.clone(),
                remote_ref: Some(target.merge.clone()),
                already_committed: status == "already-pushed",
                binding_execution_id: Some(binding.execution_id.clone()),
            };
            Ok(GitFinalizeOutcome {
                output: json!({"git": {
                    "operation": "push",
                    "status": status,
                    "commitHash": head,
                    "pushedRemote": target.remote,
                    "pushedBranch": target.merge.trim_start_matches("refs/heads/"),
                }}),
                disposition: GitDisposition::Committed { receipt },
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::builtin_execution::local_git::LocalGitRequest;
    use noko_session::{
        CommunicationId, ExecutionId, ExecutionStatus, GitAttemptRequest,
        GitCommitPredecessorReceipt, GitFinalizationStore, MessageDeliveryKind,
        MessageLifecycleStatus, PluginExecutionIdentity, SessionId, SessionSnapshot, SessionStatus,
        SessionStore, StepExecution, WorkflowMessage,
    };
    use noko_sqlitex::turso::params;
    use noko_store_sqlite::attempt_proof::{self, ClaimedStore};
    use noko_workflow::{
        model::{NodeId, PluginId, StepId, WorkflowDefinition, WorkflowId},
        validate::{DefaultValidator, PluginCatalog, ValidationContext},
    };
    use std::{
        os::unix::fs::PermissionsExt,
        path::Path,
        process::Command,
        sync::atomic::{AtomicBool, Ordering},
    };

    #[test]
    fn only_network_remotes_are_accepted() {
        for url in [
            "https://example.invalid/r.git",
            "ssh://git@example.invalid/r.git",
            "git@example.invalid:team/r.git",
        ] {
            assert!(network_remote(url), "{url}");
        }
        for url in [
            "/srv/r.git",
            "../r.git",
            "./a:b",
            "file:///srv/r.git",
            "ext::sh -c id",
            "http://example.invalid/r.git",
            "https://token@example.invalid/r.git",
            "-oProxyCommand=x:y",
        ] {
            assert!(!network_remote(url), "{url}");
        }
    }

    fn fixture_git(directory: &Path, args: &[&str], home: &Path) -> String {
        let output = Command::new("git")
            .current_dir(directory)
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", home)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap().trim().to_owned()
    }

    #[tokio::test]
    async fn fenced_claim_after_remote_inspection_does_not_push() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let work = root.join("work");
        let remote = root.join("remote.git");
        let app = root.join("app");
        for path in [&work, &remote, &app] {
            std::fs::create_dir(path).unwrap();
        }
        std::fs::set_permissions(&app, std::fs::Permissions::from_mode(0o700)).unwrap();
        let git = |directory: &Path, args: &[&str]| fixture_git(directory, args, &app);
        git(&remote, &["init", "--bare", "--initial-branch=main"]);
        git(&work, &["init", "--initial-branch=main"]);
        git(&work, &["config", "user.name", "Fixture Author"]);
        git(&work, &["config", "user.email", "fixture@example.invalid"]);
        git(
            &work,
            &["commit", "--allow-empty", "--no-gpg-sign", "-m", "base"],
        );
        git(
            &work,
            &["remote", "add", "origin", remote.to_str().unwrap()],
        );
        git(&work, &["push", "-u", "origin", "main"]);
        let base = git(&remote, &["rev-parse", "refs/heads/main"]);
        git(
            &work,
            &[
                "commit",
                "--allow-empty",
                "--no-gpg-sign",
                "-m",
                "candidate",
            ],
        );
        let head = git(&work, &["rev-parse", "HEAD"]);

        let config = json!({"allowPush": true, "expectedCommitHashTemplate": head});
        let source = serde_json::from_value(json!({"id":"gitfixture",
            "nodes":[{"id":"push", "kind":"plugin", "pluginId":"noko/git-push", "version":"1", "config":config}],
            "steps":[{"id":"push", "nodeId":"push"}]})).unwrap();
        let definition = WorkflowDefinition::materialize(source).unwrap();
        let catalog = PluginCatalog {
            allowed: [PluginId::new("noko/git-push").unwrap()].into(),
        };
        let workflow = DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap();
        let workflow_id = WorkflowId::new("gitfixture").unwrap();
        let step_id = StepId::new("push").unwrap();
        let session_id = SessionId::new("session").unwrap();
        let execution_id = ExecutionId::new("execution").unwrap();
        let now = chrono::Utc::now();
        let created = SessionSnapshot {
            session_id: session_id.clone(),
            root_session_id: session_id.clone(),
            parent_session_id: None,
            workflow_id: workflow_id.clone(),
            status: SessionStatus::Created,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        let commit_id = ExecutionId::new("commit").unwrap();
        let payload = json!({"git": {"commitHash": head}});
        let mut prepared = created.clone();
        prepared.executions.push(StepExecution {
            execution_id: commit_id.clone(),
            step_id: StepId::new("commit").unwrap(),
            node_id: NodeId::new("commit").unwrap(),
            attempt: 1,
            status: ExecutionStatus::Completed,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({}),
            accepted_output: Some(payload.clone()),
            output_digest: None,
            started_at: now,
            completed_at: Some(now),
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        });
        prepared.messages.push(WorkflowMessage {
            communication_id: CommunicationId::new("delivery").unwrap(),
            from_step_id: StepId::new("commit").unwrap(),
            to_step_id: step_id.clone(),
            source_step_execution_id: commit_id.clone(),
            lifecycle_status: MessageLifecycleStatus::Delivered,
            delivery_kind: MessageDeliveryKind::Direct,
            payload,
            created_order: 1,
            created_at: now,
            transition_condition: None,
        });
        let mut running = prepared.clone();
        running.status = SessionStatus::Running;
        running.current_step_id = Some(step_id.clone());
        running.executions.push(StepExecution {
            execution_id: execution_id.clone(),
            step_id: step_id.clone(),
            node_id: NodeId::new("push").unwrap(),
            attempt: 1,
            status: ExecutionStatus::Running,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({}),
            accepted_output: None,
            output_digest: None,
            started_at: now,
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        });
        let store = Arc::new(SqliteStore::from_database(
            noko_store_sqlite::schema::open(&app).unwrap(),
        ));
        attempt_proof::create_claimed(&store, &created, "owner", "gitfixture", &json!({}), "g1")
            .unwrap();
        attempt_proof::save_claimed(&store, &created, &prepared, "owner", "g1").unwrap();
        attempt_proof::transfer(&store, &prepared, &running, "owner", "g1", &execution_id).unwrap();
        let running = store.load(&session_id).unwrap();
        let receipt = GitFinalizationReceipt {
            route: GitRoute::Commit,
            journal_key: "key".into(),
            journal_digest: "digest".into(),
            operation_token: "token".into(),
            candidate: head.clone(),
            branch: "refs/heads/main".into(),
            remote_ref: None,
            already_committed: false,
            binding_execution_id: Some(commit_id.clone()),
        };
        let receipt_bytes = serde_json::to_vec(&receipt).unwrap();
        let receipt_digest = noko_memory::digest::sha256_hex(&receipt_bytes);
        store.immediate_transaction(|tx| {
            tx.connection().execute(
                "INSERT INTO workflow_attempt_proofs(session_id,attempt_id,owner,settled) VALUES (?1,?2,'owner',1)",
                params![session_id.as_str(), commit_id.as_str()],
            ).unwrap();
            tx.connection().execute(
                "INSERT INTO workflow_git_attempts(session_id,execution_id,owner,workflow_id,step_id,node_id,route,chain_id,ordinal,capability_digest,state,receipt_json,receipt_digest,journal_key) VALUES (?1,?2,'owner','gitfixture','commit','commit','commit',?3,1,?3,'committed',?4,?5,'key')",
                params![session_id.as_str(), commit_id.as_str(), "a".repeat(64), receipt_bytes, receipt_digest],
            ).unwrap();
            Ok(())
        }).unwrap();
        let binding = GitAttemptRequest {
            session_id: session_id.clone(),
            execution_id: execution_id.clone(),
            workflow_id: "gitfixture".into(),
            step_id: "push".into(),
            node_id: "push".into(),
            route: GitRoute::Push,
            capability_digest: "a".repeat(64),
        };
        let mut record = ClaimedStore::bind(&store, &running, "owner", "g1")
            .unwrap()
            .stage_git_attempt(&binding)
            .unwrap();
        record.commit_predecessor = Some(GitCommitPredecessorReceipt {
            settlement_execution_id: commit_id,
            settlement_step_id: "commit".into(),
            receipt,
        });
        let grant = super::super::LocalGitGrant::prepare(LocalGitRequest {
            workflow: "gitfixture",
            working_dir: &work,
            app_root: &app,
            environment: vec![
                ("PATH".into(), "/usr/bin:/bin".into()),
                ("HOME".into(), app.to_str().unwrap().into()),
            ],
            allow_push: true,
            allow_local_remotes: true,
            test_hooks: None,
        })
        .await
        .unwrap();
        let authority = Arc::new(Authority {
            owner: "owner".into(),
            workflow,
            pinned: None,
            store: store.clone(),
            authorized_claims: Default::default(),
        });
        let port = LocalPushPort {
            authority,
            store: store.clone(),
            owner: "owner".into(),
            grant,
        };
        let identity = PluginExecutionIdentity {
            workflow_execution_id: session_id.clone(),
            step_execution_id: execution_id.clone(),
            attempt: 1.try_into().unwrap(),
            predecessors: vec![],
        };
        let context = PluginDispatchContext {
            workflow_id: &workflow_id,
            step_id: &step_id,
            execution_identity: Some(&identity),
            fanout_join: None,
        };
        let request = PluginExecutionRequest {
            operation_id: noko_runner::dispatch::plugin::operation_id(
                session_id.as_str(),
                execution_id.as_str(),
            ),
            input: json!({}),
            attachments: vec![],
            cancel: CancellationToken::new(),
        };
        let authored = PluginAuthoredContext {
            version: Some("1"),
            config: config.as_object(),
        };
        assert!(
            port.authority
                .authorize(&request, authored, context, &record),
            "the persisted claim and predecessor authorize the push"
        );
        assert_eq!(
            super::super::render_templates(
                &store,
                "owner",
                "noko/git-push",
                authored,
                context,
                &["expectedCommitHashTemplate"]
            )
            .unwrap()["expectedCommitHashTemplate"],
            head
        );
        let reached = Arc::new(AtomicBool::new(false));
        let reached_hook = reached.clone();
        let hook_store = store.clone();
        let hook_session = session_id.clone();
        *BEFORE_PUSH_HOOK.lock().unwrap() = Some((
            work.canonicalize().unwrap(),
            Box::new(move || {
                reached_hook.store(true, Ordering::SeqCst);
                hook_store
                    .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &hook_session))
                    .unwrap();
            }),
        ));
        let result = port.finalize(&request, authored, context, &record).await;
        *BEFORE_PUSH_HOOK.lock().unwrap() = None;
        assert!(
            reached.load(Ordering::SeqCst),
            "the push reached the final claim recheck"
        );
        assert!(matches!(
            result.unwrap().disposition,
            GitDisposition::NoEffect
        ));
        assert_eq!(git(&remote, &["rev-parse", "refs/heads/main"]), base);
    }
}

#[cfg(test)]
mod capability_value_digest_tests {
    #[test]
    fn capability_value_digest_sorts_objects() {
        let value = serde_json::from_str(r#"{"z":3,"a":{"z":2,"a":1}}"#).unwrap();
        assert_eq!(
            super::capability_value_digest(value).unwrap(),
            "d524029d89432adb98aea483212f81086e76e79bd54bb0d43a821a15acc5884e"
        );
    }
}
