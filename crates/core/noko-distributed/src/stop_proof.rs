//! Fail-closed proof that every remote execution in a session tree has stopped.
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    pin::Pin,
};

use chrono::{DateTime, Utc};
use noko_session::{
    model::{ExecutionStatus, SessionId, SessionSnapshot},
    store::StoreError,
};
use noko_workflow::model::ids::{StepId, WorkflowId};

use crate::{
    fence,
    model::{Job, JobStatus},
};

/// Remote workflow steps, indexed by workflow identifier.
pub type RemoteSteps = BTreeMap<WorkflowId, BTreeSet<StepId>>;
/// An object-safe asynchronous store operation.
pub type TreeFuture<'a, T> = Pin<Box<dyn Future<Output = Result<T, StoreError>> + Send + 'a>>;

/// Read durable nested reservations and snapshots without mutating the session store.
pub trait SessionTreeReader: Send + Sync {
    fn nested_child_session_ids<'a>(
        &'a self,
        session: &'a SessionId,
    ) -> TreeFuture<'a, Vec<SessionId>>;
    fn load_strict_read_only<'a>(
        &'a self,
        session: &'a SessionId,
    ) -> TreeFuture<'a, SessionSnapshot>;
}

/// Prove all remote jobs belonging to this session tree have stopped.
///
/// The caller must load the complete controller state and persist any expired leases
/// while holding its controller lock. A failed tree read never establishes a proof.
pub async fn proves_cancellation_stopped(
    session_id: &SessionId,
    now: DateTime<Utc>,
    remote_steps: &RemoteSteps,
    tree: &dyn SessionTreeReader,
    jobs: &mut [Job],
) -> Result<bool, StoreError> {
    let mut pending = vec![session_id.clone()];
    let mut visited = BTreeSet::new();
    let mut expected = BTreeSet::new();
    while let Some(session) = pending.pop() {
        if !visited.insert(session.clone()) {
            continue;
        }
        let snapshot = tree.load_strict_read_only(&session).await?;
        if snapshot.session_id != session {
            return Err(StoreError::NotFound);
        }
        if let Some(steps) = remote_steps.get(&snapshot.workflow_id) {
            for execution in &snapshot.executions {
                if execution.imported_from().is_none()
                    && execution.status != ExecutionStatus::Skipped
                    && steps.contains(&execution.step_id)
                {
                    expected.insert(format!("{session}/{}", execution.execution_id));
                }
            }
        }
        pending.extend(tree.nested_child_session_ids(&session).await?);
    }
    for job in jobs.iter_mut() {
        fence::expire(job, now);
    }
    let owned: Vec<_> = jobs
        .iter()
        .filter(|job| {
            job.id
                .split_once('/')
                .is_some_and(|(owner, _)| visited.iter().any(|id| id.as_str() == owner))
        })
        .collect();
    let present: BTreeSet<_> = owned.iter().map(|job| job.id.as_str()).collect();
    Ok(expected.iter().all(|id| present.contains(id.as_str()))
        && owned.iter().all(|job| {
            matches!(job.status, JobStatus::Succeeded | JobStatus::Failed)
                || (job.status == JobStatus::Cancelled
                    && (job.lease.is_none() || job.stopped_at.is_some()))
        }))
}
