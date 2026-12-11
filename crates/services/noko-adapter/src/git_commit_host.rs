//! Explicit host grant and supervised Git finalization.
use crate::{git_process_bridge::GitProcessBridge, workflow_plugin::owned::GitCommitPort};
use noko_gitexec::{
    CommitBinding, CommitGrantCandidate, CommitInput, ConfigBinding, GitCommitBackend,
    GitInvocation, GitStateRoot, HostCommitIdentity, HostGitCommitBackend, PreparePolicy,
    RepositoryLayout, TrustedGitExecutable, finalize_commit_with_bootstrap,
};
use noko_session::{
    AdapterError, AdapterFuture, GitAttemptRecord, GitDisposition, GitFinalizationReceipt,
    GitFinalizeOutcome, GitRoute, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest,
};
use ring::digest::{Context, SHA256};
use std::{path::PathBuf, sync::Arc};

/// The catalog host must verify its pinned admission and persisted running attempt.
pub trait GitCommitAuthority: Send + Sync {
    fn authorize(
        &self,
        request: &PluginExecutionRequest,
        context: PluginDispatchContext<'_>,
        authored: PluginAuthoredContext<'_>,
        record: &GitAttemptRecord,
    ) -> bool;

    /// Re-validate the claim and the staged attempt under the repository lock,
    /// immediately before the repository mutation. A claim fenced after
    /// `authorize` returned must make this false (D-P11-XWF-R4-ACCEPT).
    fn recheck_before_mutation(&self, record: &GitAttemptRecord) -> bool;
}

/// Explicit host-provisioned authority; no field is sourced from workflow input.
pub struct GitCommitHost {
    pub candidate: CommitGrantCandidate,
    pub identity: HostCommitIdentity,
    pub owner: String,
    pub origin: String,
    pub workflow: String,
    pub repository: PathBuf,
    pub common_dir: PathBuf,
    pub state_root: PathBuf,
    pub reserved: Vec<PathBuf>,
    pub git: TrustedGitExecutable,
    pub bridge: Arc<GitProcessBridge>,
    pub authority: Arc<dyn GitCommitAuthority>,
}

fn no_effect() -> GitFinalizeOutcome {
    GitFinalizeOutcome {
        output: serde_json::json!({}),
        disposition: GitDisposition::NoEffect,
    }
}
fn denied() -> AdapterError {
    AdapterError("Git finalization unauthorized".into())
}
fn base_digest(authored: PluginAuthoredContext<'_>) -> Result<String, AdapterError> {
    let mut config = authored.config.cloned().map(serde_json::Value::Object);
    if let Some(value) = &mut config {
        value.sort_all_objects();
    }
    let config = serde_json::to_vec(&config).map_err(|_| denied())?;
    let version = serde_json::to_vec(&authored.version).map_err(|_| denied())?;
    let mut hash = Context::new(&SHA256);
    for part in [b"commit".as_slice(), version.as_slice(), config.as_slice()] {
        hash.update(&(part.len() as u64).to_be_bytes());
        hash.update(part);
    }
    Ok(hash
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}
impl GitCommitPort for GitCommitHost {
    fn capability_digest(&self, base: &str) -> Result<String, AdapterError> {
        if !self.candidate.matches(
            &self.owner,
            &self.origin,
            &self.workflow,
            &self.repository,
            &self.common_dir,
        ) {
            return Err(denied());
        }
        let grant = self
            .candidate
            .bind_capability_digest(base)
            .map_err(|_| denied())?;
        self.identity
            .bind_capability_digest(&grant)
            .map_err(|_| denied())
    }
    fn finalize<'a>(
        &'a self,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
        record: &'a GitAttemptRecord,
    ) -> AdapterFuture<'a, GitFinalizeOutcome> {
        Box::pin(async move {
            macro_rules! preflight {
                ($value:expr) => {
                    match $value {
                        Ok(value) => value,
                        Err(_) => return Ok(no_effect()),
                    }
                };
            }
            let identity = preflight!(context.execution_identity.ok_or_else(denied));
            let base = preflight!(base_digest(authored));
            let grant_base = preflight!(self.candidate.bind_capability_digest(&base));
            let digest = preflight!(self.capability_digest(&base));
            let b = &record.binding;
            if request.cancel.is_cancelled()
                || !self.authority.authorize(request, context, authored, record)
                || context.workflow_id.as_str() != self.workflow
                || b.workflow_id != self.workflow
                || b.step_id != context.step_id.as_str()
                || b.session_id != identity.workflow_execution_id
                || b.execution_id != identity.step_execution_id
                || b.route != GitRoute::Commit
                || record.ordinal != identity.attempt.get()
                || record.predecessors != identity.predecessors
                || b.capability_digest != digest
            {
                return Ok(no_effect());
            }
            #[derive(serde::Deserialize)]
            #[serde(deny_unknown_fields)]
            struct Input {
                files: Vec<String>,
                message: String,
            }
            let input: Input = preflight!(serde_json::from_value(request.input.clone()));
            let (max_files, max_message, timeout) = self.candidate.limits();
            if input.files.len() > max_files || input.message.len() > max_message {
                return Ok(no_effect());
            }
            let binding = CommitBinding {
                repository: preflight!(self.repository.to_str().ok_or_else(denied)).to_owned(),
                workflow_id: b.workflow_id.clone(),
                step_id: b.step_id.clone(),
                route: "commit".into(),
                chain_id: record.chain_id.clone(),
                workflow_execution_id: b.session_id.to_string(),
                step_execution_id: b.execution_id.to_string(),
                attempt: record.ordinal,
                capability_digest: digest,
            };
            let predecessors: Vec<String> = record
                .predecessors
                .iter()
                .map(ToString::to_string)
                .collect();
            let input = CommitInput {
                files: input.files,
                message: input.message,
            };
            let repo = self.repository.clone();
            let common = self.common_dir.clone();
            let state = self.state_root.clone();
            let reserved = self.reserved.clone();
            let git = self.git.clone();
            let host_identity = self.identity.clone();
            let authority = Arc::clone(&self.authority);
            let recheck_record = record.clone();
            let deadline = tokio::time::Instant::now() + timeout;
            let wall_deadline =
                chrono::Utc::now() + preflight!(chrono::Duration::from_std(timeout));
            let result = self
                .bridge
                .execute(
                    deadline,
                    request.cancel.clone(),
                    move |run, retain, cancelled| {
                        let operation = || -> Result<_, noko_gitexec::CommitError> {
                            let layout = RepositoryLayout::admit(&repo, &common)
                                .map_err(|_| noko_gitexec::CommitError::Binding)?;
                            let config = ConfigBinding::admit(&layout)
                                .map_err(|_| noko_gitexec::CommitError::Binding)?;
                            let root = GitStateRoot::open(&state, &reserved)?;
                            let bootstrap =
                                root.bootstrap(&layout, &config, &reserved, cancelled)?;
                            retain(Arc::new(bootstrap.custody()));
                            let mut runner = |spec| {
                                run(spec).map_err(|_| noko_fsafe::FsafeError::IdentityChanged)
                            };
                            let locked =
                                bootstrap.discover_locked(&git, wall_deadline, &mut runner)?;
                            let hooks = locked.store().empty_hooks()?;
                            let invocation = GitInvocation {
                                git: &git,
                                repository: locked.repository(),
                                empty_hooks: &hooks,
                                store: locked.store(),
                                deadline: wall_deadline,
                            };
                            let mut backend = HostGitCommitBackend {
                                backend: GitCommitBackend {
                                    invocation,
                                    store: locked.store(),
                                    policy: PreparePolicy {
                                        verified_owner_noreply: None,
                                        environment: &[],
                                    },
                                    run: &mut runner,
                                },
                                identity: &host_identity,
                                base_capability_digest: &grant_base,
                            };
                            // The claim may have been fenced since `authorize`: recheck
                            // under the repository lock, before any ref mutation.
                            if !authority.recheck_before_mutation(&recheck_record) {
                                return Err(noko_gitexec::CommitError::Binding);
                            }
                            finalize_commit_with_bootstrap(
                                &locked,
                                &mut backend,
                                &binding,
                                &input,
                                &predecessors,
                                retain,
                            )
                        };
                        operation()
                    },
                )
                .await?
                .map_err(|_| AdapterError("Git finalization failed".into()))?;
            let execution =
                noko_session::ExecutionId::new(&result.journal.binding.step_execution_id)
                    .map_err(|_| denied())?;
            let receipt = GitFinalizationReceipt {
                route: GitRoute::Commit,
                journal_key: result.journal_key,
                journal_digest: result.journal_digest,
                operation_token: result.journal.operation_token,
                candidate: result.journal.candidate,
                branch: result.journal.branch,
                remote_ref: None,
                already_committed: result.already_committed,
                binding_execution_id: Some(execution.clone()),
            };
            let disposition = if execution != record.binding.execution_id {
                GitDisposition::Replayed {
                    receipt,
                    from: execution,
                }
            } else {
                GitDisposition::Committed { receipt }
            };
            Ok(GitFinalizeOutcome {
                output: serde_json::json!({}),
                disposition,
            })
        })
    }
}

#[cfg(all(test, unix))]
#[path = "git_commit_host_tests.rs"]
mod tests;

#[cfg(test)]
mod ordering_tests {
    use super::*;

    #[test]
    fn commit_base_digest_sorts_nested_config() {
        let config: serde_json::Value =
            serde_json::from_str(r#"{"z":3,"a":{"z":1,"a":2}}"#).unwrap();
        let authored = PluginAuthoredContext {
            version: Some("1"),
            config: config.as_object(),
        };
        assert_eq!(
            base_digest(authored).unwrap(),
            "0d195981597f73f659a3d6ce18e71fd1c386fb956fad1a5ab1a9abd1ce526f38"
        );
    }
}
