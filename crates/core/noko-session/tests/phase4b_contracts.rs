use chrono::{TimeZone, Utc};
use noko_session::{
    AdapterFuture, CommunicationId, ExecutionId, ExecutionStatus, InvocationKey, MemStore,
    MessageDeliveryKind, MessageLifecycleStatus, NestedInvocation, NestedInvocationKind,
    NestedInvocationPhase, NestedInvocationStore, NestedJournalUpdate, NestedPublicationCommit,
    NestedReservation, NodeOutcome, PluginExecutionRequest, PluginExecutor, SessionId,
    SessionSnapshot, SessionStatus, SessionStore, SnapshotLoader, StoreError, WorkflowMessage,
};
use noko_workflow::{
    model::{PluginId, StepId, WorkflowId},
    plugin::AuthorizedPluginTarget,
};
use serde_json::json;
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

fn reservation() -> NestedReservation {
    let parent = SessionId::new("parent").unwrap();
    let execution = ExecutionId::new("execution").unwrap();
    NestedReservation {
        key: InvocationKey::derive(&parent, &execution, "branch"),
        parent_session_id: parent,
        source_step_execution_id: execution,
        branch_id: "branch".into(),
        kind: NestedInvocationKind::Fanout,
        child_session_id: SessionId::new("child").unwrap(),
        metadata: json!({}),
    }
}

fn snapshot(id: &str, parent: Option<&str>, seconds: i64) -> SessionSnapshot {
    let id = SessionId::new(id).unwrap();
    let time = Utc.timestamp_opt(seconds, 0).unwrap();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: parent.map(|p| SessionId::new(p).unwrap()),
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: time,
        updated_at: time,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}

fn message(key: &InvocationKey) -> WorkflowMessage {
    WorkflowMessage {
        communication_id: key.parent_communication_id().unwrap(),
        from_step_id: StepId::new("from").unwrap(),
        to_step_id: StepId::new("to").unwrap(),
        source_step_execution_id: ExecutionId::new("execution").unwrap(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Fanout,
        payload: json!({"result": 1}),
        created_order: 1,
        created_at: Utc.timestamp_opt(1, 0).unwrap(),
        transition_condition: None,
    }
}

#[test]
fn skipped_and_legacy_fence_round_trip() {
    assert_eq!(
        serde_json::to_value(ExecutionStatus::Skipped).unwrap(),
        json!("skipped")
    );
    assert_eq!(
        serde_json::from_value::<ExecutionStatus>(json!("skipped")).unwrap(),
        ExecutionStatus::Skipped
    );
    assert_eq!(
        serde_json::to_value(ExecutionStatus::Completed).unwrap(),
        json!("completed")
    );
    let legacy = json!({"reservation": reservation(), "phase": "recoveryRequired"});
    let invocation: NestedInvocation = serde_json::from_value(legacy.clone()).unwrap();
    assert_eq!(invocation.recovery_reason, None);
    assert_eq!(invocation.terminal_receipt_digest, None);
    assert!(invocation.is_fenced());
    assert_eq!(
        invocation.effective_recovery_reason(),
        Some("recovery_required: legacy fence without recorded reason")
    );
    assert_eq!(serde_json::to_value(invocation).unwrap(), legacy);
    assert!(
        InvocationKey("A".repeat(64))
            .parent_communication_id()
            .is_err()
    );
    assert!(
        InvocationKey("a".repeat(63))
            .parent_communication_id()
            .is_err()
    );
}

#[test]
fn mismatched_reservation_key_is_rejected_without_insertion() {
    let store = MemStore::new();
    let mut request = reservation();
    request.key = InvocationKey("a".repeat(64));
    assert!(matches!(
        store.reserve(&request),
        Err(StoreError::InvocationConflict)
    ));
    assert!(
        NestedInvocationStore::load(&store, &request.key)
            .unwrap()
            .is_none()
    );
}

#[test]
fn recovery_and_terminal_are_immutable_on_conflict() {
    let store = MemStore::new();
    let request = reservation();
    let key = &request.key;
    store.reserve(&request).unwrap();
    let terminal = store
        .record_child_terminal(key, &request.child_session_id, b"receipt")
        .unwrap();
    assert_eq!(terminal.phase, NestedInvocationPhase::ChildTerminal);
    assert!(terminal.terminal_receipt_digest.is_some());
    assert_eq!(store.hydrate(key, "terminal").unwrap(), b"receipt");
    assert_eq!(
        store
            .record_child_terminal(key, &request.child_session_id, b"receipt")
            .unwrap(),
        terminal
    );
    assert!(matches!(
        store.record_child_terminal(key, &request.child_session_id, b"different"),
        Err(StoreError::InvocationConflict)
    ));
    assert_eq!(
        NestedInvocationStore::load(&store, key).unwrap().unwrap(),
        terminal
    );
    assert!(
        store
            .attach(key, &request.child_session_id, "terminal", b"receipt")
            .is_err()
    );
    let fenced = store
        .require_recovery(key, "child_running_ambiguous")
        .unwrap();
    assert_eq!(
        fenced.recovery_reason.as_deref(),
        Some("child_running_ambiguous")
    );
    assert_eq!(
        store
            .require_recovery(key, "child_running_ambiguous")
            .unwrap(),
        fenced
    );
    assert!(matches!(
        store.require_recovery(key, "different"),
        Err(StoreError::InvocationConflict)
    ));
    assert!(matches!(
        store.ensure_child_allowed(key),
        Err(StoreError::InvocationConflict)
    ));
    assert!(matches!(
        store.record_child_terminal(key, &request.child_session_id, b"receipt"),
        Err(StoreError::InvocationConflict)
    ));
    assert_eq!(
        NestedInvocationStore::load(&store, key).unwrap().unwrap(),
        fenced
    );
}

#[test]
fn publication_is_atomic_and_delivery_is_idempotent() {
    let store = MemStore::new();
    let request = reservation();
    let parent = snapshot("parent", None, 1);
    let reserve = NestedPublicationCommit {
        parent_snapshot: parent.clone(),
        update: NestedJournalUpdate::Reserve(request.clone()),
    };
    store.commit_nested_publication(&reserve).unwrap();
    assert_eq!(store.load_snapshot(&parent.session_id).unwrap(), parent);
    assert!(
        NestedInvocationStore::load(&store, &request.key)
            .unwrap()
            .is_some()
    );
    let msg = message(&request.key);
    let deliver = NestedPublicationCommit {
        parent_snapshot: parent.clone(),
        update: NestedJournalUpdate::Deliver {
            key: request.key.clone(),
            message: msg.clone(),
        },
    };
    assert!(store.commit_nested_publication(&deliver).unwrap());
    assert!(matches!(
        store.ensure_child_allowed(&request.key),
        Err(StoreError::InvocationConflict)
    ));
    let saved = store.load_snapshot(&parent.session_id).unwrap();
    assert_eq!(saved.messages, vec![msg.clone()]);
    assert!(!store.commit_nested_publication(&deliver).unwrap());
    assert_eq!(store.load_snapshot(&parent.session_id).unwrap(), saved);
    let mut divergent = msg.clone();
    divergent.payload = json!({"result": 2});
    let bad = NestedPublicationCommit {
        parent_snapshot: parent.clone(),
        update: NestedJournalUpdate::Deliver {
            key: request.key.clone(),
            message: divergent,
        },
    };
    assert!(matches!(
        store.commit_nested_publication(&bad),
        Err(StoreError::InvocationConflict)
    ));
    assert_eq!(store.load_snapshot(&parent.session_id).unwrap(), saved);
    let mut wrong = msg;
    wrong.communication_id = CommunicationId::new("wrong").unwrap();
    let bad = NestedPublicationCommit {
        parent_snapshot: parent.clone(),
        update: NestedJournalUpdate::Deliver {
            key: request.key.clone(),
            message: wrong,
        },
    };
    assert!(matches!(
        store.commit_nested_publication(&bad),
        Err(StoreError::InvocationConflict)
    ));
    assert_eq!(store.load_snapshot(&parent.session_id).unwrap(), saved);
    assert!(matches!(
        store.require_recovery(&request.key, "late"),
        Err(StoreError::InvocationConflict)
    ));
}

#[test]
fn child_snapshots_are_sorted_and_scoped() {
    let store = MemStore::new();
    for value in [
        snapshot("z", Some("parent"), 2),
        snapshot("b", Some("parent"), 1),
        snapshot("a", Some("parent"), 1),
        snapshot("other", Some("elsewhere"), 0),
    ] {
        store.save(&value).unwrap();
    }
    let ids: Vec<_> = store
        .list_child_snapshots(&SessionId::new("parent").unwrap())
        .unwrap()
        .into_iter()
        .map(|s| s.session_id.to_string())
        .collect();
    assert_eq!(ids, ["a", "b", "z"]);
}

#[tokio::test]
async fn plugin_executor_is_object_safe_and_executes() {
    struct Executor;
    impl PluginExecutor for Executor {
        fn execute<'a>(
            &'a self,
            _: &'a AuthorizedPluginTarget,
            request: &'a PluginExecutionRequest,
        ) -> AdapterFuture<'a, NodeOutcome> {
            Box::pin(async move {
                Ok(NodeOutcome {
                    output: request.input.clone(),
                })
            })
        }
    }
    let executor: Arc<dyn PluginExecutor> = Arc::new(Executor);
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/example").unwrap(),
    };
    let request = PluginExecutionRequest {
        operation_id: "operation".into(),
        input: json!({"ok": true}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    assert_eq!(
        executor.execute(&target, &request).await.unwrap().output,
        request.input
    );
    assert_eq!(
        executor
            .execute_with_events(&target, &request, None)
            .await
            .unwrap()
            .output,
        request.input
    );

    struct Sink(std::sync::Mutex<Vec<noko_session::contracts::PluginExecutionEvent>>);
    impl noko_session::contracts::PluginEventSink for Sink {
        fn emit<'a>(
            &'a self,
            event: noko_session::contracts::PluginExecutionEvent,
        ) -> AdapterFuture<'a, ()> {
            Box::pin(async move {
                self.0.lock().unwrap().push(event);
                Ok(())
            })
        }
    }
    struct Streaming;
    impl PluginExecutor for Streaming {
        fn execute<'a>(
            &'a self,
            _: &'a AuthorizedPluginTarget,
            _: &'a PluginExecutionRequest,
        ) -> AdapterFuture<'a, NodeOutcome> {
            Box::pin(async {
                Ok(NodeOutcome {
                    output: json!(null),
                })
            })
        }
        fn execute_with_events<'a>(
            &'a self,
            _: &'a AuthorizedPluginTarget,
            _: &'a PluginExecutionRequest,
            events: Option<Arc<dyn noko_session::contracts::PluginEventSink>>,
        ) -> AdapterFuture<'a, NodeOutcome> {
            Box::pin(async move {
                events
                    .unwrap()
                    .emit(noko_session::contracts::PluginExecutionEvent {
                        kind: "progress".into(),
                        payload: json!(42),
                    })
                    .await?;
                Ok(NodeOutcome {
                    output: json!("done"),
                })
            })
        }
    }
    let sink = Arc::new(Sink(std::sync::Mutex::new(Vec::new())));
    let streaming: Arc<dyn PluginExecutor> = Arc::new(Streaming);
    assert_eq!(
        streaming
            .execute_with_events(&target, &request, Some(sink.clone()))
            .await
            .unwrap()
            .output,
        json!("done")
    );
    assert_eq!(sink.0.lock().unwrap()[0].payload, json!(42));
}

#[test]
fn execution_metadata_helpers_preserve_wire_format() {
    let mut execution: noko_session::StepExecution = serde_json::from_value(json!({
        "executionId":"execution", "stepId":"step", "nodeId":"node", "attempt":1,
        "status":"completed", "failureKind":null, "failureReason":null,
        "inputSnapshot":{}, "acceptedOutput":null, "outputDigest":null,
        "startedAt":"2026-01-01T00:00:00Z", "completedAt":null,
        "tokens":0, "cost":0, "durationMs":0, "backend":null, "metadata":{"existing":1}
    }))
    .unwrap();
    execution.set_imported_from(json!({"session":"original"}));
    execution.set_recent_backend_events(json!(["progress"]));
    execution.set_streamed_response_text("text".to_string());
    execution.set_pending_route_publication(json!({"route":"next"}));
    execution.set_completes_root_without_output(true);
    assert_eq!(
        execution.imported_from(),
        Some(json!({"session":"original"}))
    );
    assert_eq!(execution.recent_backend_events(), Some(json!(["progress"])));
    assert_eq!(execution.streamed_response_text(), Some("text".to_string()));
    assert_eq!(
        execution.pending_route_publication(),
        Some(json!({"route":"next"}))
    );
    assert_eq!(execution.completes_root_without_output(), Some(true));
    let wire = serde_json::to_value(&execution).unwrap();
    assert_eq!(wire["metadata"]["existing"], json!(1));
    assert_eq!(wire["metadata"]["streamedResponseText"], json!("text"));
    assert_eq!(
        serde_json::from_value::<noko_session::StepExecution>(wire).unwrap(),
        execution
    );
}

#[test]
fn fenced_reservation_publication_does_not_replace_snapshot() {
    let store = MemStore::new();
    let request = reservation();
    let parent = snapshot("parent", None, 1);
    let commit = NestedPublicationCommit {
        parent_snapshot: parent.clone(),
        update: NestedJournalUpdate::Reserve(request.clone()),
    };
    store.commit_nested_publication(&commit).unwrap();
    store.require_recovery(&request.key, "ambiguous").unwrap();
    let mut changed = commit;
    changed.parent_snapshot.variables = json!({"changed": true});
    assert!(matches!(
        store.commit_nested_publication(&changed),
        Err(StoreError::InvocationConflict)
    ));
    assert_eq!(store.load_snapshot(&parent.session_id).unwrap(), parent);
}
