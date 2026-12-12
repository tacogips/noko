//! Local commit of a launcher result and its outbox receipt.
use std::io;

use super::SubTaskStore;
use crate::framing::ArtifactHeader;

/// Routing and capacity for a committed result.
pub struct SubResultContext<'a> {
    pub task: &'a str,
    pub target: &'a str,
    pub epoch: u64,
    pub now_ms: i64,
    pub outbox_capacity: usize,
}

/// Commit launcher output locally, then queue its receipt and release the slot.
/// If queueing fails, retry with the same outcome; OutputStore deduplicates by
/// drone and attempt. The workspace patch, when present, must already be durable.
pub fn commit_launch_result(
    store: &mut SubTaskStore,
    outputs: &mut noko_orchestrator::output_ref::OutputStore,
    plan: &noko_orchestrator::caps::ResolvedLaunchPlan,
    outcome: &noko_orchestrator::launcher::LaunchOutcome,
    patch: Option<ArtifactHeader>,
    ctx: &SubResultContext<'_>,
) -> io::Result<crate::outbox::EnqueueOutcome> {
    use noko_orchestrator::{
        ids::OutputRefId, output_ref::AllowedTopics, receipt::DroneCompletionReceipt,
    };
    let task_id: crate::ids::MeshTaskId = ctx.task.parse().map_err(io::Error::other)?;
    if task_id.drone != plan.drone_id {
        return Err(io::Error::other("result identity mismatch"));
    }
    let attempt = u64::from(plan.attempt);
    let receipt = DroneCompletionReceipt {
        drone_id: plan.drone_id,
        topic: plan.topic.clone(),
        status: outcome.terminal,
        exit_code: outcome.exit_code,
        steps_completed: outcome.steps_completed,
        artifact_count: u32::try_from(outcome.artifacts.len()).map_err(io::Error::other)?,
        output_ref: OutputRefId::try_from(uuid::Uuid::nil()).map_err(io::Error::other)?,
    };
    let output_ref = outputs
        .commit_default(
            plan.drone_id,
            plan.attempt,
            &plan.topic,
            &outcome.output.media_type,
            std::fs::File::open(&outcome.output.path)?,
            receipt,
        )
        .map_err(io::Error::other)?;
    let output = outputs
        .resolve_authorized(&AllowedTopics::Only(vec![plan.topic.clone()]), output_ref)
        .map_err(io::Error::other)?
        .ok_or_else(|| io::Error::other("committed output missing"))?;
    let params = crate::rpc::ResultParams {
        task_id: ctx.task.into(),
        attempt_id: attempt,
        receipt: crate::rpc::DelegatedReceipt {
            status: format!("{:?}", outcome.terminal),
            exit_code: outcome.exit_code,
            steps_completed: outcome.steps_completed.into(),
            artifact_count: u64::try_from(outcome.artifacts.len()).map_err(io::Error::other)?,
        },
        output: ArtifactHeader {
            purpose: crate::framing::ArtifactPurpose::Output,
            task_id: ctx.task.into(),
            attempt_id: attempt,
            sha256: output.sha256,
            byte_len: output.byte_len,
            media_type: output.media_type,
        },
        patch,
        epoch: ctx.epoch,
    };
    let entry = crate::outbox::Entry::new(
        crate::outbox::OutboxKey {
            target_env: ctx.target.into(),
            task_id: ctx.task.into(),
            attempt_id: attempt.to_string(),
            op: crate::outbox::OutboxOp::DroneResult,
            request_id: String::new(),
        },
        serde_json::to_string(&params).map_err(io::Error::other)?,
        ctx.now_ms,
    );
    store
        .stage_result(&entry, ctx.outbox_capacity)
        .map_err(io::Error::other)
}

pub(super) fn commit_empty_result(
    store: &mut SubTaskStore,
    outputs: &mut noko_orchestrator::output_ref::OutputStore,
    plan: &noko_orchestrator::caps::ResolvedLaunchPlan,
    ctx: &SubResultContext<'_>,
    status: &str,
) -> io::Result<crate::outbox::EnqueueOutcome> {
    use noko_orchestrator::{
        ids::OutputRefId,
        output_ref::AllowedTopics,
        receipt::{DroneCompletionReceipt, DroneTerminalStatus},
    };
    let terminal = if status == "Cancelled" {
        DroneTerminalStatus::Cancelled
    } else {
        DroneTerminalStatus::FailedError
    };
    let receipt = DroneCompletionReceipt {
        drone_id: plan.drone_id,
        topic: plan.topic.clone(),
        status: terminal,
        exit_code: None,
        steps_completed: 0,
        artifact_count: 0,
        output_ref: OutputRefId::try_from(uuid::Uuid::nil()).map_err(io::Error::other)?,
    };
    let output_ref = outputs
        .commit_default(
            plan.drone_id,
            plan.attempt,
            &plan.topic,
            "application/octet-stream",
            &[][..],
            receipt,
        )
        .map_err(io::Error::other)?;
    let output = outputs
        .resolve_authorized(&AllowedTopics::Only(vec![plan.topic.clone()]), output_ref)
        .map_err(io::Error::other)?
        .ok_or_else(|| io::Error::other("committed output missing"))?;
    let attempt = u64::from(plan.attempt);
    let params = crate::rpc::ResultParams {
        task_id: ctx.task.into(),
        attempt_id: attempt,
        receipt: crate::rpc::DelegatedReceipt {
            status: status.into(),
            exit_code: None,
            steps_completed: 0,
            artifact_count: 0,
        },
        output: ArtifactHeader {
            purpose: crate::framing::ArtifactPurpose::Output,
            task_id: ctx.task.into(),
            attempt_id: attempt,
            sha256: output.sha256,
            byte_len: output.byte_len,
            media_type: output.media_type,
        },
        patch: None,
        epoch: ctx.epoch,
    };
    let entry = crate::outbox::Entry::new(
        crate::outbox::OutboxKey {
            target_env: ctx.target.into(),
            task_id: ctx.task.into(),
            attempt_id: attempt.to_string(),
            op: crate::outbox::OutboxOp::DroneResult,
            request_id: String::new(),
        },
        serde_json::to_string(&params).map_err(io::Error::other)?,
        ctx.now_ms,
    );
    store
        .stage_result(&entry, ctx.outbox_capacity)
        .map_err(io::Error::other)
}
