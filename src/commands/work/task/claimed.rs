use crate::cli::exit::ExitStatus;
use noko_graphql::handover::{HandoverPlacement, HandoverPrincipalPolicy, RuntimeHandoverHost};
use noko_session::{
    SessionSnapshot,
    model::{FailureKind, SessionStatus},
};
use std::{num::NonZeroUsize, sync::Arc};

pub(super) fn local_host_runtime(
    owner: &str,
    task: &str,
    host_id: &str,
) -> Result<Arc<RuntimeHandoverHost>, String> {
    let policy = HandoverPrincipalPolicy {
        principal_id: owner.into(),
        tasks: [task.to_owned()].into_iter().collect(),
        placement: HandoverPlacement {
            host_id: host_id.into(),
            traits: vec![],
            backend: None,
            model: None,
        },
    };
    let capacity = NonZeroUsize::new(2).ok_or("invalid capacity")?;
    let max = NonZeroUsize::new(1_000_000).ok_or("invalid evidence limit")?;
    RuntimeHandoverHost::new(vec![policy], capacity, max)
        .map(Arc::new)
        .map_err(|e| format!("{e:?}"))
}
pub(super) fn exit_status(s: &SessionSnapshot) -> ExitStatus {
    match s.status {
        SessionStatus::Completed => ExitStatus::Success,
        SessionStatus::Suspended => ExitStatus::HandoverSuspended,
        SessionStatus::Failed if s.failure_kind == Some(FailureKind::LoopNotConverging) => {
            ExitStatus::LoopGate
        }
        _ => ExitStatus::Failure,
    }
}
pub(super) fn print_result(
    task: &str,
    attempt: &str,
    snapshot: &SessionSnapshot,
    state: Option<&str>,
    handover: Option<&str>,
) {
    let mut line = serde_json::json!({"taskId":task,"attemptId":attempt,"sessionId":snapshot.session_id.as_str(),"status":snapshot.status,"taskState":state});
    if let Some(id) = handover {
        line["handoverId"] = id.into();
    }
    println!("{line}");
}

struct LocalRoutesFactory(Arc<dyn noko_graphql::execution::ExecutionFactory>);
impl noko_graphql::execution::ExecutionFactory for LocalRoutesFactory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<noko_graphql::execution::TrustedWorkflow, noko_graphql::execution::ExecutionRejection>
    {
        self.0.resolve(name, instance)
    }
    fn driver(
        &self,
        workflow: &noko_workflow::validate::ValidatedWorkflow,
        payloads: &noko_workflow::validate::NodePayloads,
    ) -> Result<
        noko_runner::dispatch::driver::DispatchDriver,
        noko_graphql::execution::ExecutionRejection,
    > {
        let mut driver = self
            .0
            .driver(workflow, payloads)?
            .with_local_routes(payloads)
            .map_err(|_| noko_graphql::execution::ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: "Local publication is not supported".into(),
            })?;
        driver.output = Arc::new(WorkRoutes(driver.output));
        Ok(driver)
    }
}
pub(super) fn with_local_routes(
    mut executor: noko_server::work_execution::ClaimedWorkExecutor,
) -> noko_server::work_execution::ClaimedWorkExecutor {
    executor.factory = Arc::new(LocalRoutesFactory(executor.factory));
    executor
}

// The architect accepts stripping the routed handover envelope: sealing uses the
// dedicated publication path. The task serve SIGINT-to-zero behavior in
// src/cli/signals.rs is also ratified.
struct WorkRoutes(Arc<dyn noko_runner::runner::dispatch::MonitoredOutput>);
impl WorkRoutes {
    fn route_output(
        step: &noko_workflow::validate::ValidatedStep,
        mut output: serde_json::Value,
    ) -> serde_json::Value {
        if matches!(&step.plugin_target, Some(noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id }) if canonical_id.as_str() == "noko/handover-request")
            && let Some(object) = output.as_object_mut()
        {
            object.remove("handover");
        }
        output
    }
}
impl noko_runner::runner::dispatch::MonitoredOutput for WorkRoutes {
    fn validate_and_stage(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        output: serde_json::Value,
    ) -> Result<noko_runner::runner::execution::StagedStepOutput, String> {
        self.0
            .validate_and_stage(step, Self::route_output(step, output))
    }
    fn requires_shared_staging(&self) -> bool {
        self.0.requires_shared_staging()
    }
    fn validate_in_session(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &noko_session::SessionSnapshot,
        output: serde_json::Value,
    ) -> Result<
        noko_runner::runner::execution::StagedStepOutput,
        noko_runner::runner::execution::StepFailure,
    > {
        self.0
            .validate_in_session(step, snapshot, Self::route_output(step, output))
    }
    fn publish(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &noko_session::SessionSnapshot,
        execution: &noko_session::StepExecution,
    ) -> Result<Option<noko_workflow::model::StepId>, String> {
        self.0.publish(step, snapshot, execution)
    }
    fn publish_route(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &noko_session::SessionSnapshot,
        execution: &noko_session::StepExecution,
    ) -> Result<noko_runner::runner::execution::PublishedStepRoute, String> {
        self.0.publish_route(step, snapshot, execution)
    }
    fn publish_step(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &noko_session::SessionSnapshot,
        execution: &noko_session::StepExecution,
    ) -> Result<noko_runner::runner::execution::StepPublication, String> {
        self.0.publish_step(step, snapshot, execution)
    }
}

pub(super) fn settlement_snapshot(
    result: Result<SessionSnapshot, noko_server::work_execution::WorkExecutionError>,
    store: &noko_store_sqlite::SqliteStore,
    session: &str,
) -> Result<(SessionSnapshot, bool), String> {
    match result {
        Ok(snapshot) => Ok((snapshot, false)),
        Err(error) => {
            let original = error.to_string();
            let id = noko_session::SessionId::new(session).map_err(|_| original.clone())?;
            let snapshot =
                noko_session::SessionStore::load(store, &id).map_err(|_| original.clone())?;
            if snapshot.status.is_terminal() || snapshot.status == SessionStatus::Suspended {
                eprintln!("{original}");
                Ok((snapshot, true))
            } else {
                Err(original)
            }
        }
    }
}

/// Fence a stopped attempt only while its exact live lease credential still owns it.
/// The expiry adjustment and orphan reconciliation commit together, so a failed
/// reconciliation cannot shorten a lease or expose a partially fenced attempt.
pub(super) fn release_failed_attempt(
    store: &noko_store_sqlite::SqliteStore,
    session: &str,
    attempt: &str,
    fence: u64,
    credential: &[u8],
) -> Result<(), String> {
    use noko_clock::{Clock, SystemClock};
    let now = SystemClock.now();
    let expired = now
        .checked_sub_signed(chrono::TimeDelta::milliseconds(1))
        .ok_or("invalid release time")?;
    let fence = i64::try_from(fence).map_err(|e| e.to_string())?;
    let digest = noko_work::workstore::lease::credential_digest(credential);
    store.immediate_transaction(|tx| {
        let changed = tx.connection().execute(
            "UPDATE work_leases SET expires_at=?1 WHERE session_id=?2 AND fence=?3 AND state='active' AND credential_digest=?4 AND EXISTS(SELECT 1 FROM work_attempts a JOIN work_tasks t ON t.id=a.task_id WHERE a.session_id=work_leases.session_id AND a.attempt_id=?5 AND a.state IN ('prepared','running') AND t.fence=work_leases.fence)",
            (expired.to_rfc3339(), session, fence, digest, attempt),
        ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        if changed != 1 { return Err(noko_session::StoreError::InvocationConflict); }
        noko_work::workstore::orphan::fence_orphan(tx, session, now)
            .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        Ok(())
    }).map_err(|e| e.to_string())
}

#[cfg(all(test, unix))]
#[path = "claimed_tests.rs"]
mod tests;
