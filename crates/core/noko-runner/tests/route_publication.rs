#![cfg(unix)]

use noko_sqlitex::turso::params;
use std::{
    collections::BTreeMap,
    fmt::Display,
    os::unix::fs::PermissionsExt,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

use chrono::Utc;
use noko_clock::{Clock, FakeClock};
use noko_runner::{
    dispatch::{
        BackendEventReceipt, ObservedBackendEvent,
        driver::{DispatchDriver, DispatchNode},
    },
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::{MonitoredDriver, MonitoredOutput},
        execution::{PublishedStepRoute, SequentialRun, SequentialRunError, StagedStepOutput},
    },
};
use noko_session::{
    AdapterFuture, Attachment, AttachmentProjector, ExecutionStatus, ProjectedAttachment,
    ProjectionError, SessionId, SessionSnapshot, SessionStatus, SessionStore, StepExecution,
    StoreError,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, TransitionLabel, WorkflowDefinition},
    validate::{DefaultValidator, NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio_util::sync::CancellationToken;

fn workflow() -> WorkflowDefinition {
    WorkflowDefinition::materialize(serde_json::from_value(json!({
        "id":"fixture",
        "nodes":[{"id":"start","kind":"projection"},{"id":"end","kind":"projection"}],
        "transitions":[
            {"fromStepId":"start","target":{"kind":"local","toStepId":"end","label":"fixture-first"}},
            {"fromStepId":"start","target":{"kind":"local","toStepId":"end","label":"fixture-second"}}
        ]
    })).unwrap()).unwrap()
}

fn open(root: &TempDir) -> SqliteStore {
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap())
}

struct StopAfterPublish<'a>(&'a SqliteStore);

impl SessionStore for StopAfterPublish<'_> {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.0.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        if snapshot
            .executions
            .first()
            .is_some_and(|e| e.status == ExecutionStatus::Completed)
        {
            return Err(StoreError::Backend(
                "fixture final snapshot interrupted".into(),
            ));
        }
        self.0.save(snapshot)
    }
}

struct RouteOutput {
    store: Arc<SqliteStore>,
    may_select: bool,
    stages: AtomicUsize,
}

fn fixture_store_error(error: impl Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

impl MonitoredOutput for RouteOutput {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        self.stages.fetch_add(1, Ordering::SeqCst);
        Ok(stage(output))
    }

    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.publish_route(step, snapshot, execution)
            .map(|result| result.next_step_id)
    }

    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        if step.step.id.as_str() == "end" {
            return Ok(PublishedStepRoute::default());
        }
        self.store.immediate_transaction(|tx| {
            let conn = tx.connection();
            let mut statement = conn.prepare(
                "SELECT next_step,label FROM fixture_route_receipts WHERE session=?1 AND execution=?2"
            ).map_err(fixture_store_error)?;
            let key = [snapshot.session_id.as_str(), execution.execution_id.as_str()];
            let mut rows = statement.query(params![key[0], key[1]]).map_err(fixture_store_error)?;
            let (next_step, label) = if let Some(row) = rows.next().map_err(fixture_store_error)? {
                (row.get::<_, String>(0).map_err(fixture_store_error)?, row.get::<_, String>(1).map_err(fixture_store_error)?)
            } else {
                if !self.may_select {
                    return Err(fixture_store_error("receipt replay must not reselect a route"));
                }
                let label = match execution.accepted_output.as_ref().and_then(|output| output["choose"].as_str()) {
                    Some("first") => "fixture-first",
                    Some("second") => "fixture-second",
                    _ => return Err(fixture_store_error("unrecognized fixture branch")),
                };
                conn.execute(
                    "INSERT INTO fixture_route_receipts VALUES (?1,?2,?3,?4)",
                    params![key[0], key[1], "end", label],
                ).map_err(fixture_store_error)?;
                ("end".into(), label.into())
            };
            Ok(PublishedStepRoute {
                next_step_id: Some(StepId::new(next_step).map_err(fixture_store_error)?),
                transition_label: Some(TransitionLabel::new(label).map_err(fixture_store_error)?),
            })
        }).map_err(|error| error.to_string())
    }
}

struct LegacyOutput;
impl MonitoredOutput for LegacyOutput {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(stage(output))
    }

    fn publish(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok((step.step.id.as_str() == "start").then(|| StepId::new("end").unwrap()))
    }
}

fn stage(output: Value) -> StagedStepOutput {
    StagedStepOutput {
        accepted_output: output,
        pending_route_publication: json!({"selectedTransitionLabel":"untrusted-stage"}),
    }
}

struct UnusedProjector;
impl AttachmentProjector for UnusedProjector {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!("no attachments are projected by these nodes")
    }
}

struct UnusedReceipt;
impl BackendEventReceipt for UnusedReceipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        unreachable!("projection nodes do not emit backend events")
    }
}

fn driver(output: Arc<dyn MonitoredOutput>, clock: Arc<dyn Clock>) -> DispatchDriver {
    let workflow = DefaultValidator
        .validate(
            workflow(),
            &ValidationContext {
                catalog: &PluginCatalog::default(),
                actions: &[],
            },
        )
        .unwrap();
    DispatchDriver {
        workflow: Arc::new(workflow),
        nodes: BTreeMap::from([
            (NodeId::new("start").unwrap(), DispatchNode::Projection),
            (NodeId::new("end").unwrap(), DispatchNode::Projection),
        ]),
        monitored: Arc::new(MonitoredDriver {
            nodes: BTreeMap::new(),
            clock: Arc::clone(&clock),
            receipt: Arc::new(UnusedReceipt),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::clone(&output),
        }),
        output,
        clock,
        plugin_resolver: None,
        plugin_executor: None,
        projector: Arc::new(UnusedProjector),
        distributed: None,
    }
}

async fn run(
    driver: &DispatchDriver,
    store: &dyn SessionStore,
    session: SessionId,
    resume: bool,
) -> Result<SessionSnapshot, SequentialRunError> {
    WorkflowRunner::default()
        .run_sequential_with_initial_state(
            PreflightRequest {
                definition: workflow(),
                payloads: &NodePayloads::new(),
                fresh: !resume,
                resume,
                rerun: false,
                max_steps: Some(2),
                max_loop_iterations: 0,
                stall_recovery: None,
                supports_live_cross_workflow: false,
            },
            &ValidationContext {
                catalog: &PluginCatalog::default(),
                actions: &[],
            },
            session,
            &SequentialRun {
                store,
                clock: Arc::clone(&driver.clock),
                driver,
                observers: &[],
                cancel: CancellationToken::new(),
                default_step_timeout_ms: None,
            },
            json!({"choose":"second", "selectedTransitionLabel":"untrusted-output"}),
            json!({}),
        )
        .await
}

#[tokio::test]
async fn selected_route_is_saved_with_completion_and_replayed_from_receipt() {
    let root = tempfile::tempdir().unwrap();
    let clock: Arc<dyn Clock> = Arc::new(FakeClock::new(Utc::now()));
    let session = SessionId::new("route-replay").unwrap();
    {
        let store = Arc::new(open(&root));
        store.immediate_transaction(|tx| {
            tx.connection().execute_batch(
                "CREATE TABLE fixture_route_receipts(session TEXT,execution TEXT,next_step TEXT,label TEXT, PRIMARY KEY(session,execution))"
            ).map_err(fixture_store_error)
        }).unwrap();
        let output = Arc::new(RouteOutput {
            store: Arc::clone(&store),
            may_select: true,
            stages: AtomicUsize::new(0),
        });
        let driver = driver(output.clone(), Arc::clone(&clock));
        assert!(matches!(
            run(&driver, &StopAfterPublish(&store), session.clone(), false).await,
            Err(SequentialRunError::Store(_))
        ));
        assert_eq!(output.stages.load(Ordering::SeqCst), 1);
    }
    let original_execution = {
        let store = Arc::new(open(&root));
        let staged = store.load(&session).unwrap();
        let execution = &staged.executions[0];
        assert_eq!(execution.status, ExecutionStatus::Running);
        assert!(execution.metadata.get("selectedTransitionLabel").is_none());
        assert_eq!(
            execution.pending_route_publication().unwrap()["selectedTransitionLabel"],
            "untrusted-stage"
        );
        let output = Arc::new(RouteOutput {
            store: Arc::clone(&store),
            may_select: false,
            stages: AtomicUsize::new(0),
        });
        let driver = driver(output.clone(), clock);
        let route = driver
            .monitored
            .publish_route(&driver.workflow.steps[0], &staged, execution)
            .unwrap();
        assert_eq!(
            route.transition_label,
            Some(TransitionLabel::new("fixture-second").unwrap())
        );

        let resumed = run(&driver, store.as_ref(), session.clone(), true)
            .await
            .unwrap();
        assert_eq!(resumed.status, SessionStatus::Completed);
        assert_eq!(
            output.stages.load(Ordering::SeqCst),
            1,
            "only the successor was dispatched on replay"
        );
        execution.execution_id.clone()
    };
    let complete = open(&root).load(&session).unwrap();
    let [start, end] = complete.executions.as_slice() else {
        panic!("expected two completed executions")
    };
    assert_eq!(start.execution_id, original_execution);
    assert_eq!(start.status, ExecutionStatus::Completed);
    assert_eq!(
        start.selected_transition_label(),
        Some(TransitionLabel::new("fixture-second").unwrap())
    );
    assert!(start.pending_route_publication().is_none());
    assert_eq!(end.step_id.as_str(), "end");
    assert!(end.selected_transition_label().is_none());
}

#[tokio::test]
async fn persisted_legacy_publication_does_not_infer_label_from_workflow_or_output() {
    let root = tempfile::tempdir().unwrap();
    let session = SessionId::new("legacy-route").unwrap();
    {
        let clock = Arc::new(FakeClock::new(Utc::now()));
        let driver = driver(Arc::new(LegacyOutput), clock);
        let store = open(&root);
        run(&driver, &store, session.clone(), false).await.unwrap();
    }
    let completed = open(&root).load(&session).unwrap();
    assert_eq!(completed.status, SessionStatus::Completed);
    assert_eq!(completed.executions[1].step_id.as_str(), "end");
    assert!(completed.executions.iter().all(|execution| {
        execution.selected_transition_label().is_none()
            && execution.metadata.get("selectedTransitionLabel").is_none()
    }));
}
