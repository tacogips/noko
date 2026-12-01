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
            _,
            Some(
                disposition @ (GitDisposition::NoEffect
                | GitDisposition::StoppedUnknown
                | GitDisposition::Ambiguous),
            ),
        )) => (
            Err(super::StepFailure {
                kind: noko_session::FailureKind::PolicyBlocked,
                message: "Git finalization did not produce a committed result".into(),
                rerun_restart: None,
                teardown: Some(crate::attempt::TeardownResult::NotRequired),
            }),
            Some(disposition),
        ),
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
        assert!(matches!(
            classify(refusal(), true),
            Err(super::super::SequentialRunError::AmbiguousAttempt)
        ));
    }
}
