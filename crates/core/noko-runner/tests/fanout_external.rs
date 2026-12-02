#![cfg(unix)]
#[path = "fanout_external/support.rs"]
mod support;
use noko_session::{
    InvocationKey, NestedInvocationKind, NestedInvocationPhase, NestedInvocationStore,
    SessionStatus, SessionStore,
};
use noko_workflow::fanout::FanoutFailurePolicy;
use serde_json::json;
use std::sync::atomic::Ordering;
use support::Harness;

#[tokio::test]
async fn external_fanout_dispatches_children() {
    let h = Harness::new(
        vec![json!("a"), json!("b"), json!("c")],
        FanoutFailurePolicy::CollectAll,
        2,
        false,
        false,
    );
    let store = h.store();
    let result = h.fresh(&store).await.unwrap();
    assert_eq!(result.status, SessionStatus::Completed);
    let mut entries = store.list_by_parent(&h.initial.session_id).unwrap();
    entries.sort_by_key(|e| e.reservation.metadata["index"].as_u64().unwrap());
    assert_eq!(entries.len(), 3);
    for (index, e) in entries.iter().enumerate() {
        let key = InvocationKey::derive(
            &h.initial.session_id,
            &result.executions[0].execution_id,
            &format!("1:g{index}"),
        );
        assert_eq!(
            e.reservation.child_session_id.as_str(),
            format!("fanout-{}", key.0)
        );
        let pin: noko_session::PinnedCallee =
            serde_json::from_value(e.reservation.metadata["callee"].clone()).unwrap();
        assert_eq!(
            pin.definition_digest,
            noko_runner::runner::fanout::external::callee_digest(
                &support::worker(),
                &noko_workflow::validate::NodePayloads::new()
            )
        );
        let expected = noko_session::callee_journal_bytes(
            Some(&pin),
            &noko_workflow::model::StepId::new("w1").unwrap(),
            &noko_workflow::model::StepId::new("join").unwrap(),
        )
        .unwrap();
        let actual = store
            .immediate_transaction(|tx| {
                noko_store_sqlite::journal::hydrate(tx, &e.reservation.key, "callee")
            })
            .unwrap();
        assert_eq!(actual, expected);
        assert_eq!(e.reservation.kind, NestedInvocationKind::Fanout);
        assert!(matches!(
            e.phase,
            NestedInvocationPhase::ChildTerminal | NestedInvocationPhase::Delivered
        ));
        let child = SessionStore::load(&store, &e.reservation.child_session_id).unwrap();
        assert_eq!(child.workflow_id.as_str(), "worker");
        assert_eq!(
            child.parent_session_id.as_ref(),
            Some(&h.initial.session_id)
        );
        assert!(child.variables.get("parentOnly").is_none());
        assert_eq!(
            child
                .executions
                .iter()
                .map(|e| e.step_id.as_str())
                .collect::<Vec<_>>(),
            vec!["w1", "w2"]
        );
    }
    let join = result
        .messages
        .iter()
        .find_map(|m| m.payload.get("fanoutJoin"))
        .unwrap();
    for (index, item) in ["a", "b", "c"].iter().enumerate() {
        assert_eq!(
            join["branches"][index]["output"],
            json!({"item": item, "step": "w2"})
        );
    }
    assert_eq!(h.resolver.driver.calls.load(Ordering::SeqCst), 6);
    assert_eq!(h.resolver.driver.max_in_flight.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn external_unknown_callee_rejected_before_effects() {
    for variant in 0..4 {
        let h = Harness::new(
            vec![json!("a")],
            FanoutFailurePolicy::CollectAll,
            2,
            false,
            false,
        );
        match variant {
            0 => h.resolver.definitions.lock().unwrap().clear(),
            1 => {
                h.resolver.definitions.lock().unwrap().insert("worker".into(), support::definition(json!({"id":"worker","nodes":[{"id":"w1","kind":"agent"}],"transitions":[{"fromStepId":"w1","target":{"kind":"crossWorkflow","workflowId":"other"}}]})));
            }
            2 => {
                h.resolver.definitions.lock().unwrap().insert(
                    "worker".into(),
                    support::definition(
                        json!({"id":"worker","nodes":[{"id":"w1","kind":"agent"}]}),
                    ),
                );
            }
            _ => {}
        }
        let store = h.store();
        let err = if variant == 3 {
            h.fresh_without_resolver(&store).await.unwrap_err()
        } else {
            h.fresh(&store).await.unwrap_err()
        };
        match err {
            noko_runner::runner::execution::SequentialRunError::Step(failure) => {
                assert_eq!(failure.kind, noko_session::FailureKind::PolicyBlocked);
                let expected = match variant {
                    0 => "external_callee_unknown",
                    1 => "external_callee_preflight",
                    2 => "concurrency_requires_read_only",
                    _ => "external fanout requires a trusted callee resolver",
                };
                assert!(
                    failure.message.contains(expected)
                        || (variant == 1
                            && failure.message.contains("external_callee_nested_dispatch")),
                    "{}",
                    failure.message
                );
            }
            other => panic!("unexpected: {other:?}"),
        }
        let (children, waves): (i64, i64) = store.immediate_transaction(|tx| {
            Ok((tx.connection().query_row("SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id LIKE 'fanout-%'", [], |r| r.get(0)).unwrap(), tx.connection().query_row("SELECT count(*) FROM workflow_local_fanout_waves WHERE parent_session_id = ?1", [h.initial.session_id.as_str()], |r| r.get(0)).unwrap()))
        }).unwrap();
        assert_eq!((children, waves), (0, 0));
        assert_eq!(h.driver.inner.calls.load(Ordering::SeqCst), 0);
        assert_eq!(h.resolver.driver.calls.load(Ordering::SeqCst), 0);
        assert!(
            store
                .list_by_parent(&h.initial.session_id)
                .unwrap()
                .is_empty()
        );
        assert!(
            SessionStore::load(&store, &h.initial.session_id)
                .unwrap()
                .executions
                .is_empty()
        );
    }
}

#[tokio::test]
async fn external_callee_drift_fences() {
    for variant in 0..3 {
        let h = Harness::new(
            vec![json!({"id":"a","deps":[]}), json!({"id":"b","deps":["a"]})],
            FanoutFailurePolicy::CollectAll,
            1,
            true,
            false,
        );
        let store = h.store();
        h.interrupted(&store).await;
        let prior = store.list_by_parent(&h.initial.session_id).unwrap();
        assert_eq!(prior.len(), 2);
        let existing: Vec<_> = prior
            .iter()
            .filter(|entry| SessionStore::load(&store, &entry.reservation.child_session_id).is_ok())
            .map(|entry| entry.reservation.child_session_id.clone())
            .collect();
        assert_eq!(existing.len(), 1);
        assert_eq!(
            prior
                .iter()
                .filter(|entry| entry.terminal_receipt_digest.is_some())
                .count(),
            1
        );
        if variant == 1 {
            *h.resolver.authority.lock().unwrap() = "changed".into();
        } else if variant == 2 {
            h.resolver.payloads.lock().unwrap().insert(
                noko_workflow::model::NodeId::new("w1").unwrap(),
                json!({"unsupported": true}),
            );
        } else {
            h.resolver.definitions.lock().unwrap().insert("worker".into(),support::definition(json!({"id":"worker","nodes":[{"id":"w1","kind":"agent","prompt":"changed","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}},{"id":"w2","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}],"transitions":[{"fromStepId":"w1","target":{"kind":"local","toStepId":"w2"}}]})));
        }
        let error = h.resume(&store, "gen2").await.unwrap_err();
        assert!(
            error.to_string().contains("external callee drift"),
            "{error}"
        );
        let entries = store.list_by_parent(&h.initial.session_id).unwrap();
        assert_eq!(entries.len(), prior.len());
        for entry in &entries {
            if entry.terminal_receipt_digest.is_none() {
                assert_eq!(entry.phase, NestedInvocationPhase::RecoveryRequired);
                assert_eq!(
                    entry.recovery_reason.as_deref(),
                    Some("external_callee_drift")
                );
                if !existing.contains(&entry.reservation.child_session_id) {
                    assert!(
                        SessionStore::load(&store, &entry.reservation.child_session_id).is_err()
                    );
                }
            }
        }
        let parent = SessionStore::load(&store, &h.initial.session_id).unwrap();
        assert!(matches!(
            parent.status,
            SessionStatus::Running | SessionStatus::Suspended
        ));
        assert!(
            !parent
                .messages
                .iter()
                .any(|m| m.payload.get("fanoutJoin").is_some())
        );
    }
}

#[tokio::test]
async fn external_reopen_replays_once() {
    let mut h = Harness::new(
        vec![json!({"id":"a","deps":[]}), json!({"id":"b","deps":["a"]})],
        FanoutFailurePolicy::CollectAll,
        1,
        true,
        false,
    );
    {
        let store = h.store();
        h.interrupted(&store).await;
    }
    h.resolver = std::sync::Arc::new(support::Resolver::new(h.resolver.driver.clone()));
    h.driver.resolver = h.resolver.clone();
    let store = h.store();
    let child_ids: Vec<_> = store
        .list_by_parent(&h.initial.session_id)
        .unwrap()
        .iter()
        .map(|entry| entry.reservation.child_session_id.clone())
        .collect();
    let result = h.resume(&store, "gen2").await.unwrap();
    assert_eq!(result.status, SessionStatus::Completed);
    assert_eq!(h.resolver.driver.calls.load(Ordering::SeqCst), 4);
    for item in ["a", "b"] {
        for step in ["w1", "w2"] {
            assert_eq!(
                h.resolver.driver.calls_by_step.lock().unwrap().get(&(
                    json!({"id":item,"deps":if item == "a" { vec![] } else { vec!["a"] }})
                        .to_string(),
                    step.to_owned()
                )),
                Some(&1)
            );
        }
    }
    let after_ids: Vec<_> = store
        .list_by_parent(&h.initial.session_id)
        .unwrap()
        .iter()
        .map(|entry| entry.reservation.child_session_id.clone())
        .collect();
    assert_eq!(child_ids, after_ids);
    let calls = h.resolver.driver.calls.load(Ordering::SeqCst);
    let parent_calls = h.driver.inner.calls.load(Ordering::SeqCst);
    assert!(matches!(
        h.resume(&store, "gen3").await,
        Err(noko_runner::runner::execution::SequentialRunError::InvalidSession)
    ));
    let again = SessionStore::load(&store, &h.initial.session_id).unwrap();
    assert_eq!(h.driver.inner.calls.load(Ordering::SeqCst), parent_calls);
    assert_eq!(h.resolver.driver.calls.load(Ordering::SeqCst), calls);
    assert_eq!(
        again
            .messages
            .iter()
            .filter(|m| m.payload.get("fanoutJoin").is_some())
            .count(),
        1
    );
}

#[tokio::test]
async fn external_fail_fast_cancels_children() {
    let h = Harness::new(
        vec![
            json!({"id":"a","deps":[]}),
            json!({"id":"b","deps":[]}),
            json!({"id":"c","deps":["a"]}),
            json!({"id":"d","deps":[]}),
        ],
        FanoutFailurePolicy::FailFast,
        2,
        true,
        true,
    );
    let store = h.store();
    let result = h.fresh(&store).await.unwrap();
    assert_eq!(result.status, SessionStatus::Failed);
    let join = result
        .messages
        .iter()
        .find_map(|m| m.payload.get("fanoutJoin"))
        .unwrap();
    assert!(
        join["failedBranches"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v["branchId"] == "a"),
        "join: {join}"
    );
    assert_eq!(
        join["failedBranches"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v["branchId"].as_str().unwrap())
            .collect::<Vec<_>>(),
        vec!["a", "b", "c", "d"]
    );
    let branches = join["branches"].as_array().unwrap();
    assert!(
        branches
            .iter()
            .any(|b| b["branchId"] == "a" && b["status"] == "failed")
    );
    assert!(
        branches
            .iter()
            .any(|b| b["branchId"] == "b" && b["status"] == "cancelled")
    );
    assert!(branches.iter().any(|b| b["branchId"] == "c"
        && b["status"] == "skipped"
        && b["blockedBy"] == json!(["a"])));
    assert!(
        branches
            .iter()
            .any(|b| b["branchId"] == "d"
                && (b["status"] == "skipped" || b["status"] == "cancelled"))
    );
    assert!(branches.iter().all(|b| b["status"] != "completed"));
    let entries = store.list_by_parent(&h.initial.session_id).unwrap();
    for (id, status, blocked) in [
        ("a", "failed", json!([])),
        ("b", "cancelled", json!([])),
        ("c", "skipped", json!(["a"])),
    ] {
        let entry = entries
            .iter()
            .find(|e| e.reservation.metadata["branchId"] == id)
            .unwrap();
        let bytes = store
            .immediate_transaction(|tx| {
                noko_store_sqlite::journal::hydrate(tx, &entry.reservation.key, "terminal")
            })
            .unwrap();
        let receipt: noko_session::LocalFanoutReceipt = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(serde_json::to_value(receipt.status).unwrap(), status);
        assert_eq!(json!(receipt.blocked_by), blocked);
    }
    let b = entries
        .iter()
        .find(|e| e.reservation.metadata["branchId"] == "b")
        .unwrap();
    assert_eq!(
        SessionStore::load(&store, &b.reservation.child_session_id)
            .unwrap()
            .status,
        SessionStatus::Cancelled
    );
}

#[tokio::test]
async fn external_children_use_callee_history() {
    let mut h = Harness::new(
        vec![json!("a")],
        FanoutFailurePolicy::CollectAll,
        1,
        false,
        false,
    );
    let node = noko_workflow::model::NodeId::new("src").unwrap();
    h.payloads.insert(node, json!({"timeoutMs": 1000}));
    h.resolver.payloads.lock().unwrap().insert(
        noko_workflow::model::NodeId::new("w1").unwrap(),
        json!({"timeoutMs": 2000}),
    );
    let store = h.store();
    h.fresh(&store).await.unwrap();
    let entry = store
        .list_by_parent(&h.initial.session_id)
        .unwrap()
        .remove(0);
    let child = SessionStore::load(&store, &entry.reservation.child_session_id).unwrap();
    let history = &child.executions[0].input_snapshot["_rielaHistoryContract"];
    let digest = noko_runner::runner::rerun::history::commitment;
    assert_eq!(
        history["workflowDigest"],
        digest(&serde_json::to_value(support::worker().authored()).unwrap())
    );
    assert_eq!(
        history["payloadDigest"],
        digest(&serde_json::to_value(&*h.resolver.payloads.lock().unwrap()).unwrap())
    );
    assert_ne!(
        history["payloadDigest"],
        digest(&serde_json::to_value(&h.payloads).unwrap())
    );
    assert_ne!(
        history["workflowDigest"],
        digest(&serde_json::to_value(h.definition.authored()).unwrap())
    );
}

#[tokio::test]
async fn external_callee_payload_timeout_enforced() {
    use noko_workflow::model::NodeId;
    use std::time::Duration;
    for (parent_timeout, callee_timeout, expected) in [
        (1, 200, SessionStatus::Completed),
        (200, 1, SessionStatus::Failed),
    ] {
        let mut h = Harness::new(
            vec![json!("a")],
            FanoutFailurePolicy::CollectAll,
            1,
            false,
            false,
        );
        let mut parent = serde_json::to_value(h.definition.authored()).unwrap();
        parent["nodes"]
            .as_array_mut()
            .unwrap()
            .push(json!({"id":"w1","kind":"agent"}));
        h.definition = support::definition(parent);
        h.payloads.insert(
            NodeId::new("w1").unwrap(),
            json!({"timeoutMs": parent_timeout}),
        );
        h.resolver.payloads.lock().unwrap().insert(
            NodeId::new("w1").unwrap(),
            json!({"timeoutMs": callee_timeout}),
        );
        h.resolver.driver.delay_ms.store(30, Ordering::SeqCst);
        let store = h.store();
        let result = tokio::time::timeout(Duration::from_secs(5), h.fresh(&store))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result.status, expected);
        let entry = store
            .list_by_parent(&h.initial.session_id)
            .unwrap()
            .remove(0);
        let child = SessionStore::load(&store, &entry.reservation.child_session_id).unwrap();
        assert_eq!(child.status, expected);
        let history = &child.executions[0].input_snapshot["_rielaHistoryContract"];
        let digest = noko_runner::runner::rerun::history::commitment;
        assert_eq!(
            history["workflowDigest"],
            digest(&serde_json::to_value(support::worker().authored()).unwrap())
        );
        assert_eq!(
            history["payloadDigest"],
            digest(&serde_json::to_value(&*h.resolver.payloads.lock().unwrap()).unwrap())
        );
        assert_ne!(
            history["workflowDigest"],
            digest(&serde_json::to_value(h.definition.authored()).unwrap())
        );
        assert_ne!(
            history["payloadDigest"],
            digest(&serde_json::to_value(&h.payloads).unwrap())
        );
    }
}

#[tokio::test]
async fn completed_fanout_child_can_be_resumed() {
    use noko_runner::{
        preflight::PreflightRequest,
        runner::{WorkflowRunner, execution::SequentialRun},
    };
    use noko_workflow::validate::ValidationContext;
    use std::sync::Arc;
    use tokio_util::sync::CancellationToken;

    let h = Harness::new(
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
    let payloads = h.resolver.payloads.lock().unwrap().clone();
    let runtime = SequentialRun {
        store: &store,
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

#[tokio::test]
async fn external_callee_resume_fences_unknown_and_unauthorized() {
    for unauthorized in [false, true] {
        let h = Harness::new(
            vec![json!({"id":"a","deps":[]}), json!({"id":"b","deps":["a"]})],
            FanoutFailurePolicy::CollectAll,
            1,
            true,
            false,
        );
        let store = h.store();
        h.interrupted(&store).await;
        if unauthorized {
            h.resolver.resolve_failure.store(2, Ordering::SeqCst);
        } else {
            h.resolver.definitions.lock().unwrap().clear();
        }
        let error = h.resume(&store, "gen2").await.unwrap_err();
        assert!(
            error.to_string().contains("external callee drift"),
            "{error}"
        );
        let expected_reason = if unauthorized {
            "external_callee_unauthorized"
        } else {
            "external_callee_unknown"
        };
        assert!(
            store
                .list_by_parent(&h.initial.session_id)
                .unwrap()
                .iter()
                .any(|entry| {
                    entry.phase == NestedInvocationPhase::RecoveryRequired
                        && entry.recovery_reason.as_deref() == Some(expected_reason)
                })
        );
    }
}

#[tokio::test]
async fn external_callee_transient_errors_are_retryable() {
    for driver_failure in [false, true] {
        let h = Harness::new(
            vec![json!({"id":"a","deps":[]}), json!({"id":"b","deps":["a"]})],
            FanoutFailurePolicy::CollectAll,
            1,
            true,
            false,
        );
        let store = h.store();
        h.interrupted(&store).await;
        let flag = if driver_failure {
            &h.resolver.driver_failure
        } else {
            &h.resolver.resolve_failure
        };
        flag.store(1, Ordering::SeqCst);
        assert!(h.resume(&store, "gen2").await.is_err());
        assert!(
            store
                .list_by_parent(&h.initial.session_id)
                .unwrap()
                .iter()
                .all(|entry| entry.phase != NestedInvocationPhase::RecoveryRequired)
        );
        flag.store(0, Ordering::SeqCst);
        assert_eq!(
            h.resume(&store, "gen3").await.unwrap().status,
            SessionStatus::Completed
        );
    }
}
