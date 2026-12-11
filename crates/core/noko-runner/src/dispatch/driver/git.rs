//! Git finalization is dispatched only with an exact durable runner reservation.
use super::{DispatchDriver, DispatchNode, fanout_join_context, plugin_node, validate_route};
use crate::{
    attempt::TeardownResult,
    dispatch::plugin::operation_id,
    runner::execution::{StagedStepOutput, StepFailure},
};
use noko_session::{
    ExecutionId, FailureKind, GitAttemptRecord, GitAttemptRequest, GitDisposition, GitRoute,
    PluginAuthoredContext, PluginDispatchContext, PluginExecutionIdentity, PluginExecutionRequest,
    SessionSnapshot,
};
use noko_workflow::{plugin::AuthorizedPluginTarget, validate::ValidatedStep};
use ring::digest::{Context, SHA256};
use std::num::NonZeroU32;
use tokio_util::sync::CancellationToken;

fn canonical_config(
    config: Option<&serde_json::Map<String, serde_json::Value>>,
) -> Result<Vec<u8>, serde_json::Error> {
    let mut config = serde_json::to_value(config)?;
    config.sort_all_objects();
    serde_json::to_vec(&config)
}

fn failure(message: impl Into<String>) -> StepFailure {
    StepFailure::from(message.into())
}

pub(super) fn route(step: &ValidatedStep) -> Option<GitRoute> {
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

/// Whether the host can cancel this git route and prove its processes stopped.
pub(super) fn cancellable(driver: &DispatchDriver, step: &ValidatedStep) -> bool {
    let (Some(_), Some(target)) = (route(step), step.plugin_target.as_ref()) else {
        return false;
    };
    matches!(
        driver.nodes.get(&step.step.node_id),
        Some(DispatchNode::Plugin { .. })
    ) && driver.plugin_executor.as_ref().is_some_and(|executor| {
        executor.supports_step_timeout(&driver.workflow.definition.authored().id, target)
    })
}

fn authored<'a>(
    kind: &'a noko_workflow::model::NodeKind,
) -> Result<PluginAuthoredContext<'a>, StepFailure> {
    let plugin = plugin_node(kind).ok_or_else(|| failure("Git route is not a plugin"))?;
    let version = plugin
        .attributes
        .get("version")
        .map(|v| v.as_str().ok_or_else(|| failure("invalid plugin version")))
        .transpose()?;
    let config = plugin
        .attributes
        .get("config")
        .map(|v| {
            v.as_object()
                .ok_or_else(|| failure("invalid plugin configuration"))
        })
        .transpose()?;
    Ok(PluginAuthoredContext { version, config })
}

pub(super) fn request(
    driver: &DispatchDriver,
    step: &ValidatedStep,
    snapshot: &SessionSnapshot,
    execution_id: &ExecutionId,
) -> Result<Option<GitAttemptRequest>, StepFailure> {
    let Some(route) = route(step) else {
        return Ok(None);
    };
    let node = driver
        .nodes
        .get(&step.step.node_id)
        .ok_or_else(|| failure("Git node dispatch is not configured"))?;
    let kind = validate_route(&driver.workflow, step, snapshot, node)?;
    if !matches!(node, DispatchNode::Plugin { .. }) {
        return Err(failure("Git route requires local plugin dispatch"));
    }
    let metadata = authored(kind)?;
    let mut digest = Context::new(&SHA256);
    let config = canonical_config(metadata.config).map_err(|e| failure(e.to_string()))?;
    let version = serde_json::to_vec(&metadata.version).map_err(|e| failure(e.to_string()))?;
    for part in [
        route.as_str().as_bytes(),
        version.as_slice(),
        config.as_slice(),
    ] {
        digest.update(&(part.len() as u64).to_be_bytes());
        digest.update(part);
    }
    let base: String = digest
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let target = step
        .plugin_target
        .as_ref()
        .ok_or_else(|| failure("Git target missing"))?;
    let capability_digest = match &driver.plugin_executor {
        Some(executor) => executor
            .git_capability_digest(&driver.workflow.definition.authored().id, target, &base)
            .map_err(|e| failure(e.to_string()))?
            .unwrap_or(base),
        None => base,
    };
    if capability_digest.len() != 64
        || !capability_digest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err(failure("invalid Git capability digest"));
    }
    Ok(Some(GitAttemptRequest {
        session_id: snapshot.session_id.clone(),
        execution_id: execution_id.clone(),
        workflow_id: snapshot.workflow_id.to_string(),
        step_id: step.step.id.to_string(),
        node_id: step.step.node_id.to_string(),
        route,
        capability_digest,
    }))
}

pub(super) async fn execute(
    driver: &DispatchDriver,
    step: &ValidatedStep,
    snapshot: &SessionSnapshot,
    record: &GitAttemptRecord,
    cancel: CancellationToken,
) -> Result<(StagedStepOutput, GitDisposition), StepFailure> {
    if request(driver, step, snapshot, &record.binding.execution_id)?.as_ref()
        != Some(&record.binding)
        || !snapshot.executions.last().is_some_and(|e| {
            e.execution_id == record.binding.execution_id
                && e.step_id == step.step.id
                && e.node_id == step.step.node_id
                && e.status == noko_session::ExecutionStatus::Running
        })
    {
        return Err(failure("Git reservation does not match active route"));
    }
    let target = step
        .plugin_target
        .as_ref()
        .ok_or_else(|| failure("Git target missing"))?;
    let node = driver
        .nodes
        .get(&step.step.node_id)
        .ok_or_else(|| failure("Git node dispatch is not configured"))?;
    let kind = validate_route(&driver.workflow, step, snapshot, node)?;
    let DispatchNode::Plugin { input, attachments } = node else {
        return Err(failure("Git route requires local plugin dispatch"));
    };
    let executor = driver
        .plugin_executor
        .as_ref()
        .ok_or_else(|| failure("Git executor unavailable"))?;
    if let Some(resolver) = &driver.plugin_resolver
        && resolver
            .resolve(target)
            .map_err(|e| failure(e.to_string()))?
            .target
            != *target
    {
        return Err(failure("plugin resolver returned a different target"));
    }
    let attachments = attachments
        .iter()
        .map(|item| {
            driver
                .projector
                .project_for_target(target, item)
                .map_err(|e| failure(e.to_string()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let cancelled = cancel.clone();
    let execution = PluginExecutionRequest {
        operation_id: operation_id(
            snapshot.session_id.as_str(),
            record.binding.execution_id.as_str(),
        ),
        input: input.clone(),
        attachments,
        cancel,
    };
    let identity = PluginExecutionIdentity {
        workflow_execution_id: snapshot.session_id.clone(),
        step_execution_id: record.binding.execution_id.clone(),
        attempt: NonZeroU32::new(record.ordinal).ok_or_else(|| failure("invalid Git ordinal"))?,
        predecessors: record.predecessors.clone(),
    };
    let context = PluginDispatchContext {
        workflow_id: &driver.workflow.definition.authored().id,
        step_id: &step.step.id,
        execution_identity: Some(&identity),
        fanout_join: fanout_join_context(snapshot, &step.step.id),
    };
    let result = executor
        .execute_git_finalization(target, &execution, authored(kind)?, context, record)
        .await;
    if cancellable(driver, step) && cancelled.is_cancelled() {
        // A cancelled attempt never publishes. The runner keeps it ambiguous
        // unless the host proves that every git process stopped.
        let verified =
            executor.step_teardown_verified(&driver.workflow.definition.authored().id, target);
        return Err(StepFailure {
            kind: FailureKind::Cancelled,
            message: match result {
                Err(error) => error.to_string(),
                Ok(_) => "git operation finished as it was cancelled".into(),
            },
            rerun_restart: None,
            teardown: Some(if verified {
                TeardownResult::Verified
            } else {
                TeardownResult::Unverified
            }),
        });
    }
    let outcome = result.map_err(|e| failure(e.to_string()))?;
    // A host's refusal reason travels to the failure message, never to output.
    let refusal = outcome.output.get("refusal").filter(|v| v.is_string());
    if matches!(outcome.disposition, GitDisposition::NoEffect)
        || (matches!(outcome.disposition, GitDisposition::Ambiguous) && refusal.is_some())
    {
        return Ok((
            StagedStepOutput {
                accepted_output: refusal.cloned().unwrap_or_default(),
                pending_route_publication: serde_json::Value::Null,
            },
            outcome.disposition,
        ));
    }
    let staged = driver
        .output
        .validate_in_session(step, snapshot, outcome.output)?;
    Ok((staged, outcome.disposition))
}

#[cfg(test)]
mod canonical_tests {
    use super::*;
    #[test]
    fn config_matches_feature_off_bytes() {
        let value: serde_json::Value =
            serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":3}"#).unwrap();
        assert_eq!(
            canonical_config(value.as_object()).unwrap(),
            br#"{"a":3,"z":{"a":2,"z":1}}"#
        );
        assert_eq!(canonical_config(None).unwrap(), b"null");
    }
}
