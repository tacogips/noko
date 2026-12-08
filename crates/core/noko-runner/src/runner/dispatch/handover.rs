//! Agent payload of an attempt which is linked to a stalled handover predecessor.

use noko_clock::{Clock, InstantUtc};
use noko_session::{ExecutionId, FailureKind, NodePayload, SessionSnapshot, StepExecution};
use noko_workflow::{model::policy::DEFAULT_HANDOVER_TEMPLATE, validate::ValidatedStep};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    attempt::TeardownResult,
    runner::execution::StepFailure,
    stall::{
        handover::{HandoverContext, HandoverEnvironment, build_stall_handover_prompt},
        resume::{Settlement, settlement},
    },
};

/// Inputs available before the replacement attempt is dispatched.
pub(super) struct PayloadRequest<'a> {
    pub(super) step: &'a ValidatedStep,
    pub(super) snapshot: &'a SessionSnapshot,
    pub(super) execution_id: &'a ExecutionId,
    pub(super) payload: &'a NodePayload,
    pub(super) template: &'a str,
    pub(super) environment: &'a HandoverEnvironment,
    pub(super) clock: &'a dyn Clock,
    pub(super) cancel: &'a CancellationToken,
    pub(super) deadline: Option<InstantUtc>,
}

/// The settled predecessor named by the current execution's linkage.
struct Source<'a> {
    previous: &'a StepExecution,
    restart_index: u32,
    nudges: u32,
}

/// Nothing has been dispatched when these failures are returned.
fn not_dispatched(kind: FailureKind, message: &str) -> StepFailure {
    StepFailure {
        kind,
        message: message.into(),
        rerun_restart: None,
        teardown: Some(TeardownResult::NotRequired),
    }
}

fn blocked(message: &str) -> StepFailure {
    not_dispatched(FailureKind::PolicyBlocked, message)
}

fn source<'a>(request: &PayloadRequest<'a>) -> Result<Option<Source<'a>>, StepFailure> {
    let executions = &request.snapshot.executions;
    let Some(linkage) = executions
        .iter()
        .find(|item| &item.execution_id == request.execution_id)
        .and_then(|current| current.input_snapshot.get("stallRecovery"))
        .filter(|linkage| linkage.get("action").and_then(Value::as_str) == Some("handover"))
    else {
        return Ok(None);
    };
    let inconsistent = || blocked("handover replacement linkage is inconsistent");
    let id = linkage
        .get("previousExecutionId")
        .and_then(Value::as_str)
        .ok_or_else(inconsistent)?;
    let previous = executions
        .iter()
        .find(|item| item.execution_id.as_str() == id && item.step_id == request.step.step.id)
        .ok_or_else(inconsistent)?;
    let Some(Settlement::Handover {
        restart_index,
        nudges,
    }) = settlement(previous)
    else {
        return Err(inconsistent());
    };
    if linkage.get("restartIndex").and_then(Value::as_u64) != Some(u64::from(restart_index)) {
        return Err(inconsistent());
    }
    Ok(Some(Source {
        previous,
        restart_index,
        nudges,
    }))
}

async fn workspace_summary(request: &PayloadRequest<'_>) -> Result<String, StepFailure> {
    let Some(provider) = &request.environment.workspace_summary else {
        return Ok(String::new());
    };
    let deadline = async {
        match request.deadline {
            Some(deadline) => request.clock.sleep_until(deadline).await,
            None => std::future::pending().await,
        }
    };
    tokio::select! {
        biased;
        () = request.cancel.cancelled() => {
            Err(not_dispatched(FailureKind::Cancelled, "attempt cancelled"))
        }
        () = deadline => Err(not_dispatched(FailureKind::NodeTimeout, "attempt timed out")),
        summary = provider.summarize(
            &request.environment.environment,
            request.clock,
            request.cancel,
        ) => Ok(summary.unwrap_or_default()),
    }
}

/// Return the configured payload, rewritten when this attempt is a handover replacement.
pub(super) async fn attempt_payload(
    request: PayloadRequest<'_>,
) -> Result<NodePayload, StepFailure> {
    let mut payload = request.payload.clone();
    let Some(source) = source(&request)? else {
        return Ok(payload);
    };
    let original_prompt = request
        .payload
        .input
        .get("prompt")
        .and_then(Value::as_str)
        .ok_or_else(|| blocked("handover replacement requires a string prompt"))?;
    let recent_events: Vec<String> = source
        .previous
        .recent_backend_events()
        .as_ref()
        .and_then(Value::as_array)
        .map(|events| events.iter().map(Value::to_string).collect())
        .unwrap_or_default();
    let streamed_text = source.previous.streamed_response_text().unwrap_or_default();
    let workspace_summary = workspace_summary(&request).await?;
    let template = if request.template.trim().is_empty() {
        DEFAULT_HANDOVER_TEMPLATE
    } else {
        request.template
    };
    let prompt = build_stall_handover_prompt(
        template,
        &HandoverContext {
            original_prompt,
            step_id: request.step.step.id.as_str(),
            node_id: request.step.step.node_id.as_str(),
            consecutive_nudges: source.nudges,
            handover_restart_index: source.restart_index,
            previous_execution_id: source.previous.execution_id.as_str(),
            recent_events: &recent_events,
            streamed_text: &streamed_text,
            workspace_summary: &workspace_summary,
        },
        &request.environment.redactor,
    )
    .map_err(|_| blocked("handover prompt could not be rendered"))?;
    payload.input["prompt"] = prompt.into();
    // A wedged backend conversation must never be reused.
    payload.input["sessionPolicy"] = json!({"mode": "new"});
    Ok(payload)
}
