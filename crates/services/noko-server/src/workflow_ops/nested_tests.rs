use super::*;
use noko_workflow::fanout::FanoutFailurePolicy;
use std::sync::atomic::Ordering;

#[allow(dead_code)]
mod support {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../core/noko-runner/tests/fanout_external/support.rs"
    ));
}

#[tokio::test]
async fn completed_fanout_child_resumes_through_child_store() {
    let h = support::Harness::new(
        vec![json!("a")],
        FanoutFailurePolicy::CollectAll,
        1,
        false,
        false,
    );
    let store = h.store();
    h.fresh(&store).await.unwrap();
    let entry = store
        .list_by_parent(&h.initial.session_id)
        .unwrap()
        .remove(0);
    let child = SessionStore::load(&store, &entry.reservation.child_session_id).unwrap();
    assert_eq!(child.status, SessionStatus::Completed);
    let wrapped = ChildStore {
        store: &store,
        child: &child.session_id,
    };
    let payloads = h.resolver.payloads.lock().unwrap().clone();
    let runtime = SequentialRun {
        store: &wrapped,
        clock: Arc::new(noko_clock::FakeClock::new(h.initial.created_at)),
        driver: &*h.resolver.driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let request = PreflightRequest {
        definition: support::worker(),
        payloads: &payloads,
        fresh: false,
        resume: true,
        rerun: false,
        max_steps: Some(10),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let calls = h.resolver.driver.calls.load(Ordering::SeqCst);
    let resumed = WorkflowRunner::default()
        .run_sequential(
            request,
            &ValidationContext {
                catalog: &h.catalog,
                actions: &[],
            },
            child.session_id.clone(),
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(resumed, child);
    assert_eq!(h.resolver.driver.calls.load(Ordering::SeqCst), calls);
}

struct Counted(std::sync::atomic::AtomicUsize);
impl ChildDriverFactory for Counted {
    fn build(
        &self,
        _: &ValidatedWorkflow,
        _: &NodePayloads,
        _: chrono::DateTime<chrono::Utc>,
        _: std::time::Duration,
    ) -> Result<MonitoredDriver, AdapterError> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Err(AdapterError("synthetic factory".into()))
    }
}

/// Riela refuses calls from generated workflows ("generated workflows cannot
/// call other workflows"), so a created child never gets live cross-workflow
/// support; preflight rejects it before any driver is built.
#[test]
fn a_generated_child_cannot_call_another_workflow() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::os::unix::fs::PermissionsExt::from_mode(0o700)).unwrap();
    let store = SqliteStore::from_database(noko_store_sqlite::schema::open(&root).unwrap());
    let runner = WorkflowRunner::default();
    let factory = Counted(Default::default());
    let lock = tokio::sync::Mutex::new(());
    let launcher = NestedWorkflowLauncher {
        store: &store,
        runner: &runner,
        driver_factory: &factory,
        backend: "codex-agent",
        model: "synthetic",
        timeout: std::time::Duration::from_secs(1),
        clock: Arc::new(noko_clock::SystemClock),
        lock: &lock,
        cancel: CancellationToken::new(),
        max_steps: 10,
    };
    let catalog = Default::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let payloads = NodePayloads::default();
    let child = |transitions: serde_json::Value| {
        WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id": "child",
                "nodes": [{"id": "a", "kind": "agent"}],
                "steps": [{"id": "s", "nodeId": "a", "transitions": transitions},
                    {"id": "t", "nodeId": "a"}]}))
            .unwrap(),
        )
        .unwrap()
    };
    assert!(
        launcher
            .prepare(child(json!([{"toStepId": "t"}])), &payloads, &validation)
            .is_err()
    );
    assert_eq!(
        factory.0.load(Ordering::SeqCst),
        1,
        "control reaches the driver"
    );
    let call = json!([{"toWorkflowId": "other", "toStepId": "s", "resumeStepId": "t"}]);
    assert!(
        launcher
            .prepare(child(call), &payloads, &validation)
            .is_err()
    );
    assert_eq!(
        factory.0.load(Ordering::SeqCst),
        1,
        "the call is refused first"
    );
}
