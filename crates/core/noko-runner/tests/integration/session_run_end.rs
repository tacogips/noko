//! The driver is told when the run loop of a session ends, whatever the outcome.
//! Reused vendor conversations live exactly that long.

use std::{
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
};

use noko_clock::FakeClock;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{ExecutionId, MemStore, SessionId, SessionSnapshot, StepExecution};
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use tokio_util::sync::CancellationToken;

/// Records dispatches and run ends in the order they happened.
#[derive(Default)]
struct Driver {
    fail: bool,
    log: Mutex<Vec<String>>,
}

impl StepExecutionDriver for Driver {
    fn end_session_run(&self, session: &SessionId) {
        self.log.lock().unwrap().push(format!("end {session}"));
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.log
            .lock()
            .unwrap()
            .push(format!("dispatch {} {}", snapshot.session_id, step.step.id));
        Box::pin(async move {
            if self.fail {
                return Err(StepFailure::from("injected failure".to_owned()));
            }
            Ok(StagedStepOutput {
                accepted_output: json!({}),
                pending_route_publication: json!({}),
            })
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}

async fn run(driver: &Driver, store: &MemStore, id: &SessionId, resume: bool) {
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = PreflightRequest {
        definition: WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap(),
        )
        .unwrap(),
        payloads: &payloads,
        fresh: !resume,
        resume,
        rerun: false,
        max_steps: Some(4),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let runtime = SequentialRun {
        store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let _ = WorkflowRunner::default()
        .run_sequential(request, &context, id.clone(), &runtime)
        .await;
}

#[tokio::test]
async fn a_completed_run_ends_once_after_its_last_dispatch() {
    let driver = Driver::default();
    let store = MemStore::new();
    let id = SessionId::new("run-1").unwrap();
    run(&driver, &store, &id, false).await;
    assert_eq!(
        *driver.log.lock().unwrap(),
        ["dispatch run-1 n", "end run-1"]
    );
}

#[tokio::test]
async fn a_failed_run_ends_and_each_run_reports_only_its_own_session() {
    let driver = Driver {
        fail: true,
        ..Default::default()
    };
    let store = MemStore::new();
    for name in ["run-2", "run-3"] {
        run(&driver, &store, &SessionId::new(name).unwrap(), false).await;
    }
    assert_eq!(
        *driver.log.lock().unwrap(),
        [
            "dispatch run-2 n",
            "end run-2",
            "dispatch run-3 n",
            "end run-3"
        ]
    );
}
