//! Step-deadline cancellation for the local git routes.
//!
//! Cancellation kills the running git process group (`SIGTERM`, then `SIGKILL`),
//! so git removes its own lock files. Noko never removes a lock file; whatever
//! is left, and how far the operation got, is reported in the step failure.
use super::{LocalGitGrant, git_command};
use noko_adapter::workflow_plugin::BuiltinWorkflow;
use noko_procrun::{CommandSpec, ProcessReport, ProcessRunner, RunResult, ShutdownProof};
use noko_session::{
    AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest,
};
use noko_workflow::{model::WorkflowId, plugin::AuthorizedPluginTarget};
use serde_json::{Map, Value};
use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

/// Git process groups started and not yet proven stopped. A dropped or
/// unverified run stays counted.
#[derive(Clone, Default)]
pub(super) struct Live(Arc<AtomicUsize>);

impl Live {
    pub(super) fn start(&self) {
        self.0.fetch_add(1, Ordering::AcqRel);
    }

    pub(super) fn settle(&self, report: &ProcessReport) {
        if report.shutdown != ShutdownProof::Unverified {
            self.0.fetch_sub(1, Ordering::AcqRel);
        }
    }

    pub(super) fn stopped(&self) -> bool {
        self.0.load(Ordering::Acquire) == 0
    }

    /// Run one git command in its own process group and track its shutdown.
    pub(super) async fn run(
        &self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Option<RunResult> {
        self.start();
        let report = noko_procrun::SystemProcessRunner
            .run_with_shutdown(spec, cancel)
            .await;
        self.settle(&report);
        report.result.ok()
    }
}

/// Whether git ran to a normal, complete and successful end.
fn succeeded(result: &RunResult) -> bool {
    result.exit_code == 0 && !result.signaled && !result.truncated
}

/// The repository state a commit started from.
pub(super) struct Before {
    head: Option<String>,
    branch: Option<String>,
}

impl LocalGitGrant {
    async fn probe(&self, arguments: &[&str]) -> Option<RunResult> {
        self.git.require_current().ok()?;
        let mut spec = git_command(&self.git_path, &self.repository, arguments);
        spec.env.push(("GIT_OPTIONAL_LOCKS".into(), "0".into()));
        spec.env.push(("GIT_LITERAL_PATHSPECS".into(), "1".into()));
        self.live.run(spec, CancellationToken::new()).await
    }

    async fn line(&self, arguments: &[&str]) -> Option<String> {
        let result = self.probe(arguments).await?;
        succeeded(&result).then(|| {
            String::from_utf8_lossy(&result.stdout)
                .trim_end()
                .to_owned()
        })
    }

    pub(super) async fn before_commit(&self) -> Before {
        Before {
            head: self.line(&["rev-parse", "--verify", "HEAD"]).await,
            branch: self.line(&["symbolic-ref", "--quiet", "HEAD"]).await,
        }
    }

    fn lock_files(&self, branch: Option<&str>) -> Vec<PathBuf> {
        let mut paths = vec![
            self.git_dir.join("index.lock"),
            self.git_dir.join("HEAD.lock"),
            self.common_dir.join("packed-refs.lock"),
        ];
        if let Some(branch) = branch {
            paths.push(self.common_dir.join(format!("{branch}.lock")));
        }
        paths.retain(|path| path.symlink_metadata().is_ok());
        paths
    }

    /// Describe what a cancelled commit left behind.
    pub(super) async fn cancelled_commit(&self, before: &Before, files: &[String]) -> String {
        let branch = before.branch.as_deref();
        let name = branch.unwrap_or("HEAD");
        let head = self.line(&["rev-parse", "--verify", "HEAD"]).await;
        let mut report = match (&before.head, &head) {
            (Some(old), Some(new)) if old == new => {
                format!("git commit cancelled: {name} was not updated")
            }
            (Some(_), Some(new)) => {
                let mut arguments = vec!["diff", "--cached", "--quiet", "HEAD", "--"];
                arguments.extend(files.iter().map(String::as_str));
                let synchronized = self
                    .probe(&arguments)
                    .await
                    .is_some_and(|result| succeeded(&result));
                if synchronized {
                    format!("git commit cancelled after {name} advanced to {new}")
                } else {
                    format!(
                        "git commit cancelled after {name} advanced to {new}, but the index was \
                         not updated for the committed files (inspect with git status)"
                    )
                }
            }
            _ => "git commit cancelled: the branch state could not be read".to_owned(),
        };
        let locks = self.lock_files(branch);
        if locks.is_empty() {
            report.push_str("; no git lock file remains");
        } else {
            let locks: Vec<_> = locks.iter().map(|p| p.display().to_string()).collect();
            report.push_str(&format!(
                "; lock file left in place: {} (remove it only after confirming no git process \
                 uses the repository)",
                locks.join(", ")
            ));
        }
        report
    }
}

/// Declares the local git routes cancellable; everything else passes through.
struct Cancellable {
    workflow: WorkflowId,
    commit: bool,
    push: bool,
    live: Live,
    fallback: Arc<dyn BuiltinWorkflow>,
}

impl Cancellable {
    fn owns(&self, workflow: &WorkflowId, target: &AuthorizedPluginTarget) -> bool {
        let AuthorizedPluginTarget::BuiltIn { canonical_id } = target else {
            return false;
        };
        workflow == &self.workflow
            && match canonical_id.as_str() {
                "noko/git-commit" => self.commit,
                "noko/git-push" => self.push,
                _ => false,
            }
    }
}

/// Wrap `fallback` when this adapter's git ports are the operator's local grant.
/// A route served by a registry grant keeps that grant's (absent) contract.
pub(in crate::builtin_execution) fn bind_cancellation(
    grant: Option<&LocalGitGrant>,
    workflow: &WorkflowId,
    local_commit: bool,
    local_push: bool,
    fallback: Arc<dyn BuiltinWorkflow>,
) -> Arc<dyn BuiltinWorkflow> {
    match grant.filter(|grant| grant.workflow == workflow.as_str()) {
        Some(grant) => Arc::new(Cancellable {
            workflow: workflow.clone(),
            commit: local_commit,
            push: local_push && grant.allow_push,
            live: grant.live.clone(),
            fallback,
        }),
        None => fallback,
    }
}

impl BuiltinWorkflow for Cancellable {
    fn supports_step_timeout(&self, id: &WorkflowId, target: &AuthorizedPluginTarget) -> bool {
        self.owns(id, target) || self.fallback.supports_step_timeout(id, target)
    }
    fn step_teardown_verified(&self, id: &WorkflowId, target: &AuthorizedPluginTarget) -> bool {
        if self.owns(id, target) {
            self.live.stopped()
        } else {
            self.fallback.step_teardown_verified(id, target)
        }
    }
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback.execute(id, request)
    }
    fn execute_configured<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        configuration: Option<&'a Map<String, Value>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback.execute_configured(id, request, configuration)
    }
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback.execute_authored(id, request, authored)
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback
            .execute_for_workflow(id, request, authored, workflow_id)
    }
    fn execute_for_step<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback
            .execute_for_step(id, request, authored, context)
    }
}

#[cfg(test)]
mod tests {
    use super::{RunResult, succeeded};

    #[test]
    fn a_signaled_or_truncated_git_run_did_not_succeed() {
        let clean = RunResult::default();
        assert!(succeeded(&clean));
        for result in [
            RunResult {
                exit_code: 1,
                ..RunResult::default()
            },
            RunResult {
                signaled: true,
                ..RunResult::default()
            },
            RunResult {
                truncated: true,
                ..RunResult::default()
            },
        ] {
            assert!(!succeeded(&result), "{result:?}");
        }
    }
}
