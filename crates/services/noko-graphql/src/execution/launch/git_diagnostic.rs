//! The one run failure whose recorded reason reaches the caller: a Git step
//! that timed out. Its reason states what the cancelled command left in the
//! repository (branch, index and lock files) and carries no command output,
//! remote URL or credential. Every other failure stays redacted.
use noko_session::{ExecutionStatus, FailureKind, SessionId, SessionStore};
use noko_workflow::{model::StepId, plugin::AuthorizedPluginTarget, validate::ValidatedWorkflow};
use std::{collections::BTreeSet, path::Path};

/// Steps bound to a built-in Git commit or push.
pub(super) fn git_steps(workflow: &ValidatedWorkflow) -> BTreeSet<StepId> {
    workflow
        .steps
        .iter()
        .filter(|step| {
            matches!(
                &step.plugin_target,
                Some(AuthorizedPluginTarget::BuiltIn { canonical_id })
                    if matches!(canonical_id.as_str(), "noko/git-commit" | "noko/git-push")
            )
        })
        .map(|step| step.step.id.clone())
        .collect()
}

/// Report the latest execution of `session` when it is a timed-out Git step, in
/// the words `session status` shows.
pub(super) fn timed_out(
    store: &dyn SessionStore,
    session: &SessionId,
    git_steps: &BTreeSet<StepId>,
    repository: Option<&Path>,
) -> Option<String> {
    if git_steps.is_empty() {
        return None;
    }
    let snapshot = store.load(session).ok()?;
    let execution = snapshot.executions.last().filter(|execution| {
        execution.status == ExecutionStatus::Failed
            && execution.failure_kind == Some(FailureKind::NodeTimeout)
            && git_steps.contains(&execution.step_id)
    })?;
    let repository = repository.map_or_else(
        || "the run working directory".to_owned(),
        |path| format!("'{}'", path.display()),
    );
    Some(format!(
        "Workflow execution failed: git step '{}' timed out in repository {repository}: {}",
        execution.step_id,
        execution.failure_reason.as_deref()?
    ))
}
