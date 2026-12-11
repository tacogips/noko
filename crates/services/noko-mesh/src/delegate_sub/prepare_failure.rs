//! Durable terminal results for attempts that fail during preparation.
use std::io;

use super::{SubResultContext, SubTaskStore};
use noko_orchestrator::{
    ids::OutputRefId,
    output_ref::{AllowedTopics, OutputStore},
    receipt::{DroneCompletionReceipt, DroneTerminalStatus},
};

pub(super) fn commit(
    store: &mut SubTaskStore,
    outputs: &mut OutputStore,
    req: &crate::rpc::DelegateParams,
    ctx: &SubResultContext<'_>,
) -> io::Result<()> {
    let task: crate::ids::MeshTaskId = req.task_id.parse().map_err(io::Error::other)?;
    let topic = req.topic_id.parse().map_err(io::Error::other)?;
    let attempt = req.attempt_id.try_into().map_err(io::Error::other)?;
    let receipt = DroneCompletionReceipt {
        drone_id: task.drone,
        topic,
        status: DroneTerminalStatus::FailedError,
        exit_code: None,
        steps_completed: 0,
        artifact_count: 0,
        output_ref: OutputRefId::try_from(uuid::Uuid::nil()).map_err(io::Error::other)?,
    };
    let output_ref = outputs
        .commit_default(
            task.drone,
            attempt,
            &receipt.topic,
            "text/plain",
            &b"prepare_failed"[..],
            receipt.clone(),
        )
        .map_err(io::Error::other)?;
    let output = outputs
        .resolve_authorized(&AllowedTopics::Only(vec![receipt.topic]), output_ref)
        .map_err(io::Error::other)?
        .ok_or_else(|| io::Error::other("committed output missing"))?;
    let params = crate::rpc::ResultParams {
        task_id: req.task_id.clone(),
        attempt_id: req.attempt_id,
        receipt: crate::rpc::DelegatedReceipt {
            status: "FailedError".into(),
            exit_code: None,
            steps_completed: 0,
            artifact_count: 0,
        },
        output: crate::framing::ArtifactHeader {
            purpose: crate::framing::ArtifactPurpose::Output,
            task_id: req.task_id.clone(),
            attempt_id: req.attempt_id,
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
            task_id: req.task_id.clone(),
            attempt_id: req.attempt_id.to_string(),
            op: crate::outbox::OutboxOp::DroneResult,
            request_id: String::new(),
        },
        serde_json::to_string(&params).map_err(io::Error::other)?,
        ctx.now_ms,
    );
    store
        .stage_result(&entry, ctx.outbox_capacity)
        .map_err(io::Error::other)?;
    Ok(())
}
