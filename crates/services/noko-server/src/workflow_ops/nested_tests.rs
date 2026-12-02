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
