#![cfg(unix)]
#[path = "fanout_external/support.rs"]
#[allow(dead_code)]
mod support;

use noko_runner::runner::execution::SequentialRunError;
use noko_session::{FailureKind, NestedInvocationStore, SessionStore};
use noko_workflow::fanout::FanoutFailurePolicy;
use serde_json::json;
use std::sync::atomic::Ordering;
use support::Harness;

fn nested(id: &str, next: &str) -> noko_workflow::model::WorkflowDefinition {
    support::definition(
        json!({"id":id,"nodes":[{"id":"w1","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}},{"id":"w2","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}],"transitions":[{"fromStepId":"w1","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"w2","externalWorkflowId":next,"fanoutDecl":{"groupId":"nested","itemsFrom":"/items","concurrency":1}}}]}),
    )
}

#[tokio::test]
async fn external_cycle_and_depth_overflow_are_rejected_before_branch_effects() {
    for (ids, expected) in [
        (vec![("worker", "parent")], "external_callee_cycle"),
        (
            vec![
                ("worker", "two"),
                ("two", "three"),
                ("three", "four"),
                ("four", "five"),
            ],
            "external_callee_depth_exceeded",
        ),
    ] {
        let h = Harness::new(
            vec![json!("a")],
            FanoutFailurePolicy::CollectAll,
            1,
            false,
            false,
        );
        for (id, next) in ids {
            h.resolver
                .definitions
                .lock()
                .unwrap()
                .insert(id.into(), nested(id, next));
        }
        let store = h.store();
        match h.fresh(&store).await.unwrap_err() {
            SequentialRunError::Step(failure) => {
                assert_eq!(failure.kind, FailureKind::PolicyBlocked);
                assert_eq!(failure.message, expected);
            }
            other => panic!("unexpected error: {other:?}"),
        }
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
        assert_eq!(h.driver.inner.calls.load(Ordering::SeqCst), 0);
        assert_eq!(h.resolver.driver.calls.load(Ordering::SeqCst), 0);
    }
}

#[tokio::test]
async fn external_nested_two_and_three_levels_execute_and_persist_pin_chains() {
    for depth in [2, 3] {
        let h = Harness::new(
            vec![
                json!({"items":[{"items":["leaf"]}]}),
                json!({"items":[{"items":["leaf"]}]}),
            ],
            FanoutFailurePolicy::CollectAll,
            1,
            false,
            false,
        );
        for (id, next) in [("worker", "two"), ("two", "three")]
            .into_iter()
            .take(depth - 1)
        {
            h.resolver
                .definitions
                .lock()
                .unwrap()
                .insert(id.into(), nested(id, next));
            h.resolver
                .driver
                .nested_targets
                .lock()
                .unwrap()
                .insert(id.into(), next.into());
        }
        if depth == 2 {
            h.resolver
                .definitions
                .lock()
                .unwrap()
                .insert("two".into(), support::worker());
        } else {
            h.resolver
                .definitions
                .lock()
                .unwrap()
                .insert("three".into(), support::worker());
        }
        // The leaf definition must have the matching workflow identity.
        let leaf = if depth == 2 { "two" } else { "three" };
        h.resolver.definitions.lock().unwrap().insert(leaf.into(), support::definition(json!({"id":leaf,"nodes":[{"id":"w1","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}},{"id":"w2","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}],"transitions":[{"fromStepId":"w1","target":{"kind":"local","toStepId":"w2"}}]})));
        let store = h.store();
        h.interrupted(&store).await;
        drop(store);
        let store = h.store();
        let result = h.resume(&store, "gen2").await.unwrap();
        assert_eq!(result.status, noko_session::SessionStatus::Completed);
        let mut parent = h.initial.session_id.clone();
        for expected in 1..=depth {
            let invocations = store.list_by_parent(&parent).unwrap();
            assert_eq!(invocations.len(), if expected == 1 { 2 } else { 1 });
            let parent_snapshot = SessionStore::load(&store, &parent).unwrap();
            let dispatch = noko_session::LocalFanoutDispatch::from_metadata(
                &invocations[0].reservation.metadata,
            )
            .unwrap();
            assert_eq!(dispatch.depth, u32::try_from(expected).unwrap());
            let expected_digest = (expected > 1).then(|| {
                noko_session::dispatch_digest(&parent_snapshot.metadata["externalPinChain"])
            });
            assert_eq!(dispatch.parent_pin_digest, expected_digest);
            parent = invocations[0].reservation.child_session_id.clone();
            let child = SessionStore::load(&store, &parent).unwrap();
            assert_eq!(
                child.metadata["externalPinChain"].as_array().unwrap().len(),
                expected
            );
        }
        drop(store);
        let reopened = h.store();
        assert_eq!(
            SessionStore::load(&reopened, &parent).unwrap().status,
            noko_session::SessionStatus::Completed
        );
    }
}

#[tokio::test]
async fn external_nested_drift_after_reopen_fences_pending_invocation() {
    let h = Harness::new(
        vec![json!({"items":["first", "second"]})],
        FanoutFailurePolicy::CollectAll,
        1,
        false,
        false,
    );
    h.resolver
        .definitions
        .lock()
        .unwrap()
        .insert("worker".into(), nested("worker", "two"));
    h.resolver
        .driver
        .nested_targets
        .lock()
        .unwrap()
        .insert("worker".into(), "two".into());
    h.resolver.definitions.lock().unwrap().insert("two".into(), support::definition(json!({"id":"two","nodes":[{"id":"w1","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}},{"id":"w2","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}],"transitions":[{"fromStepId":"w1","target":{"kind":"local","toStepId":"w2"}}]})));
    let store = h.store();
    h.interrupted_at(&store, true).await;
    let outer = store.list_by_parent(&h.initial.session_id).unwrap();
    let child_id = outer[0].reservation.child_session_id.clone();
    let nested = store.list_by_parent(&child_id).unwrap();
    assert!(!nested.is_empty());
    assert!(
        nested
            .iter()
            .any(|entry| entry.terminal_receipt_digest.is_none())
    );
    drop(store);
    h.resolver.definitions.lock().unwrap().insert("two".into(), support::definition(json!({"id":"two","nodes":[{"id":"w1","kind":"agent","prompt":"changed","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}},{"id":"w2","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}],"transitions":[{"fromStepId":"w1","target":{"kind":"local","toStepId":"w2"}}]})));
    let store = h.store();
    let result = h.resume(&store, "gen2").await;
    assert!(
        matches!(result, Err(SequentialRunError::ExternalCalleeDrift)),
        "drift must prevent nested completion: {result:?}"
    );
    let nested = store.list_by_parent(&child_id).unwrap();
    assert!(
        nested
            .iter()
            .any(|entry| entry.recovery_reason.as_deref() == Some("external_callee_drift"))
    );
}
