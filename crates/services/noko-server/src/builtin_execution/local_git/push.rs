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

    async fn push(&self, head: &str, branch: &str, cancel: &CancellationToken) -> Push {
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
        serde_json::to_vec(&value)
            .map(|bytes| hex(&bytes))
            .map_err(|_| AdapterError("Git transport unavailable".into()))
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
                .push(&head, &predecessor.receipt.branch, &request.cancel)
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
    use super::network_remote;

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
}
