//! Validate a driver's Git reservation against the runner's validated route.
use noko_session::{ExecutionId, GitAttemptRequest, GitLineageError, GitRoute, SessionSnapshot};
use noko_workflow::{plugin::AuthorizedPluginTarget, validate::ValidatedStep};

fn route(step: &ValidatedStep) -> Option<GitRoute> {
    let AuthorizedPluginTarget::BuiltIn { canonical_id } = step.plugin_target.as_ref()? else {
        return None;
    };
    match canonical_id.as_str() {
        "noko/git-commit" => Some(GitRoute::Commit),
        "noko/git-push" => Some(GitRoute::Push),
        "noko/git-publish-branch" => Some(GitRoute::Publish),
        _ => None,
    }
}

pub(super) fn validate(
    step: &ValidatedStep,
    snapshot: &SessionSnapshot,
    execution: &ExecutionId,
    request: Option<GitAttemptRequest>,
) -> Result<Option<GitAttemptRequest>, GitLineageError> {
    match (route(step), request) {
        (None, None) => Ok(None),
        (Some(route), Some(request))
            if request.route == route
                && request.session_id == snapshot.session_id
                && &request.execution_id == execution
                && request.workflow_id == snapshot.workflow_id.to_string()
                && request.step_id == step.step.id.to_string()
                && request.node_id == step.step.node_id.to_string() =>
        {
            Ok(Some(request))
        }
        _ => Err(GitLineageError::Unresolved),
    }
}

/// A fresh claimed attempt is staged and settled under its claim. A re-entry
/// belongs to the store that adopted the interrupted attempt.
pub(super) fn lineage<'a>(
    store: &'a dyn noko_session::SessionStore,
    claim: Option<&'a dyn noko_session::ClaimedSessionStore>,
    reentry: bool,
) -> Option<&'a dyn noko_session::GitFinalizationStore> {
    match claim {
        Some(claim) if !reentry => claim.git_finalization(),
        _ => store.git_finalization_store(),
    }
}

/// Record the route of a claimed git step, which is dispatched outside
/// `execute_claimed_owned`.
pub(super) fn record_route(
    runtime: &super::SequentialRun<'_>,
    claim: Option<&dyn noko_session::ClaimedSessionStore>,
    step: &ValidatedStep,
    snapshot: &SessionSnapshot,
    execution: &ExecutionId,
) -> Result<(), super::SequentialRunError> {
    if let Some(claim) = claim {
        runtime
            .driver
            .record_git_route(step, snapshot, execution, claim)
            .map_err(super::SequentialRunError::Step)?;
    }
    Ok(())
}

type DispatchResult = Result<
    (
        super::StagedStepOutput,
        Option<noko_session::GitDisposition>,
    ),
    super::StepFailure,
>;
type ClassifiedResult = (DispatchResult, Option<noko_session::GitDisposition>);

/// A refusal on re-entry cannot exclude an effect from the previous invocation.
pub(super) fn classify(
    result: DispatchResult,
    reentry: bool,
) -> Result<ClassifiedResult, super::SequentialRunError> {
    use noko_session::GitDisposition;
    if reentry && matches!(result, Ok((_, Some(GitDisposition::NoEffect)))) {
        return Err(super::SequentialRunError::AmbiguousAttempt);
    }
    Ok(match result {
        Ok((
            staged,
            Some(
                disposition @ (GitDisposition::NoEffect
                | GitDisposition::StoppedUnknown
                | GitDisposition::Ambiguous),
            ),
        )) => {
            let mut message = "Git finalization did not produce a committed result".to_owned();
            if let Some(reason) = staged.accepted_output.as_str() {
                message = format!("{message}: {reason}");
            }
            (
                Err(super::StepFailure {
                    kind: noko_session::FailureKind::PolicyBlocked,
                    message,
                    rerun_restart: None,
                    teardown: Some(crate::attempt::TeardownResult::NotRequired),
                }),
                Some(disposition),
            )
        }
        other => (other, None),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_session::GitDisposition;

    fn refusal()
    -> Result<(super::super::StagedStepOutput, Option<GitDisposition>), super::super::StepFailure>
    {
        Ok((
            super::super::StagedStepOutput {
                accepted_output: serde_json::Value::Null,
                pending_route_publication: serde_json::Value::Null,
            },
            Some(GitDisposition::NoEffect),
        ))
    }

    #[test]
    fn fresh_refusal_settles_but_reentry_remains_ambiguous() {
        let (result, disposition) = classify(refusal(), false).unwrap();
        assert!(result.is_err());
        assert_eq!(disposition, Some(GitDisposition::NoEffect));
        let mut explained = refusal();
        if let Ok((staged, _)) = &mut explained {
            staged.accepted_output = "synthetic reason".into();
        }
        let (result, _) = classify(explained, false).unwrap();
        assert!(matches!(
            result,
            Err(failure) if failure.message.ends_with("committed result: synthetic reason")
        ));
        assert!(matches!(
            classify(refusal(), true),
            Err(super::super::SequentialRunError::AmbiguousAttempt)
        ));
    }
}
