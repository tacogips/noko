#![cfg(unix)]

#[path = "rerun_history/admission.rs"]
mod admission;

use chrono::{TimeZone, Utc};
use noko_session::{
    CommunicationId, ExecutionId, ExecutionStatus, MessageDeliveryKind, MessageLifecycleStatus,
    ReviewPublisher, SessionId, SessionSnapshot, SessionStatus, SessionStore, StepExecution,
    StoreError, WorkflowMessage,
    store::{RerunCommit, RerunStore},
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::model::{NodeId, StepId, WorkflowId};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;
use tempfile::TempDir;

fn open(root: &TempDir) -> SqliteStore {
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap())
}

fn snapshot(id: &str) -> SessionSnapshot {
    let id = SessionId::new(id).unwrap();
    let time = Utc.timestamp_opt(1, 0).unwrap();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Failed,
        failure_kind: None,
        current_step_id: None,
        created_at: time,
        updated_at: time,
        executions: vec![StepExecution {
            execution_id: ExecutionId::new("exec").unwrap(),
            step_id: StepId::new("first").unwrap(),
            node_id: NodeId::new("node").unwrap(),
            attempt: 1,
            status: ExecutionStatus::Completed,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({"input": 1}),
            accepted_output: Some(json!({"output": 1})),
            output_digest: None,
            started_at: time,
            completed_at: Some(time),
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        }],
        messages: vec![WorkflowMessage {
            communication_id: CommunicationId::new("message").unwrap(),
            from_step_id: StepId::new("first").unwrap(),
            to_step_id: StepId::new("second").unwrap(),
            source_step_execution_id: ExecutionId::new("exec").unwrap(),
            lifecycle_status: MessageLifecycleStatus::Delivered,
            delivery_kind: MessageDeliveryKind::Direct,
            payload: json!({"output": 1}),
            created_order: 1,
            created_at: time,
            transition_condition: None,
        }],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}

fn commit(source: &SessionSnapshot) -> RerunCommit {
    let mut destination = snapshot("destination");
    destination.status = SessionStatus::Created;
    destination.parent_session_id = Some(source.session_id.clone());
    destination.root_session_id = source.root_session_id.clone();
    destination.recovery_lineage = Some(serde_json::from_value(json!({
        "entryMode": "rerun", "sourceSessionId": source.session_id.as_str(),
        "parentSessionId": source.session_id.as_str(), "rootSessionId": source.root_session_id.as_str(),
        "inputReusePolicy": "source-session"
    })).unwrap());
    destination.executions[0].set_imported_from(json!({
        "sessionId": source.session_id.as_str(), "executionId": "exec", "communicationIds": {"message":"message"}
    }));
    RerunCommit {
        expected_source: source.clone(),
        preserve_history: true,
        expected_ancestors: vec![],
        selected_execution_ids: vec![ExecutionId::new("exec").unwrap()],
        review_execution_ids: vec![],
        expected_review_receipts: vec![noko_session::ReviewReceiptBinding {
            session_id: source.session_id.clone(),
            execution_id: ExecutionId::new("exec").unwrap(),
            receipt: None,
        }],
        destination,
        owner: "owner".into(),
        workflow_name: "workflow".into(),
    }
}

fn setup(root: &TempDir) -> (SqliteStore, SessionSnapshot, RerunCommit) {
    let store = open(root);
    let source = snapshot("source");
    store
        .create_owned_snapshot(&source, "owner", "workflow")
        .unwrap();
    let request = commit(&source);
    (store, source, request)
}

fn missing(store: &SqliteStore, id: &SessionId) {
    assert!(matches!(store.load(id), Err(StoreError::NotFound)));
    assert!(store.load_owned_snapshot(id, "owner").unwrap().is_none());
}

#[test]
fn serve_rerun_admission_and_destination_commit_together() {
    let root = tempfile::tempdir().unwrap();
    let (store, _, request) = setup(&root);
    store.transaction(|tx| {
        tx.connection().execute_batch("CREATE TRIGGER reject_serve_marker BEFORE INSERT ON workflow_serve_admissions BEGIN SELECT RAISE(ABORT, 'injected marker failure'); END;")
            .map_err(|error| StoreError::Backend(error.to_string()))
    }).unwrap();
    assert!(
        store
            .commit_serve_rerun_with_destination_admission(&request, None, None)
            .is_err()
    );
    missing(&store, &request.destination.session_id);
    store
        .transaction(|tx| {
            tx.connection()
                .execute_batch("DROP TRIGGER reject_serve_marker")
                .map_err(|error| StoreError::Backend(error.to_string()))
        })
        .unwrap();
    store
        .commit_serve_rerun_with_destination_admission(&request, None, None)
        .unwrap();
    assert!(
        store
            .is_serve_admitted(&request.destination.session_id)
            .unwrap()
    );
    assert_eq!(
        store.load(&request.destination.session_id).unwrap(),
        request.destination
    );
}

#[test]
fn monitor_rerun_requires_drain_fence_and_records_successor_atomically() {
    let root = tempfile::tempdir().unwrap();
    let (store, source, request) = setup(&root);
    let epoch = store
        .acquire_monitor(&source.session_id)
        .unwrap()
        .unwrap()
        .epoch;
    assert!(
        store
            .commit_monitor_rerun(&request, None, None, epoch)
            .is_err()
    );
    missing(&store, &request.destination.session_id);
    assert!(
        store
            .record_monitor_drain(&source.session_id, epoch + 1)
            .is_err()
    );
    store
        .record_monitor_drain(&source.session_id, epoch)
        .unwrap();
    assert!(
        store
            .commit_monitor_rerun(&request, None, None, epoch + 1)
            .is_err()
    );
    store
        .commit_monitor_rerun(&request, None, None, epoch)
        .unwrap();
    assert!(
        store
            .is_serve_admitted(&request.destination.session_id)
            .unwrap()
    );
    let successor: String = store
        .transaction(|tx| {
            tx.connection().query_row(
        "SELECT successor_id FROM workflow_monitor_restarts WHERE session_id=?1 AND epoch=?2",
        params![source.session_id.as_str(), epoch], |row| row.get(0),
    ).map_err(|error| StoreError::Backend(error.to_string()))
        })
        .unwrap();
    assert_eq!(successor, request.destination.session_id.as_str());
    assert!(
        store
            .reserve_attempt_proof(
                &source.session_id,
                "owner",
                &ExecutionId::new("new-attempt").unwrap()
            )
            .is_err()
    );
}

#[test]
fn accepted_history_and_ownership_survive_reopen() {
    let root = tempfile::tempdir().unwrap();
    let (store, source, request) = setup(&root);
    store.commit_rerun(&request).unwrap();
    drop(store);
    let store = open(&root);
    assert_eq!(store.load(&source.session_id).unwrap(), source);
    assert_eq!(
        store
            .load_owned_snapshot(&request.destination.session_id, "owner")
            .unwrap(),
        Some(("workflow".into(), request.destination.clone()))
    );
    assert!(
        store
            .load_owned_snapshot(&request.destination.session_id, "other")
            .unwrap()
            .is_none()
    );
    let mut appended = request.destination.clone();
    appended.variables = json!({"continued": true});
    let mut next_execution = appended.executions[0].clone();
    next_execution.execution_id = ExecutionId::new("next-exec").unwrap();
    next_execution.step_id = StepId::new("second").unwrap();
    appended.executions.push(next_execution);
    store.save(&appended).unwrap();
    drop(store);
    assert_eq!(open(&root).load(&appended.session_id).unwrap(), appended);
}

#[test]
fn owner_workflow_and_destination_collision_fail_without_mutation() {
    let root = tempfile::tempdir().unwrap();
    let (store, source, request) = setup(&root);
    for (owner, workflow) in [("other", "workflow"), ("owner", "other")] {
        let mut invalid = request.clone();
        invalid.owner = owner.into();
        invalid.workflow_name = workflow.into();
        assert!(store.commit_rerun(&invalid).is_err());
    }
    missing(&store, &request.destination.session_id);
    let occupied = snapshot("destination");
    store
        .create_owned_snapshot(&occupied, "other", "other")
        .unwrap();
    assert!(store.commit_rerun(&request).is_err());
    drop(store);
    let store = open(&root);
    assert_eq!(store.load(&source.session_id).unwrap(), source);
    assert_eq!(
        store
            .load_owned_snapshot(&occupied.session_id, "other")
            .unwrap(),
        Some(("other".into(), occupied))
    );
}

#[test]
fn changed_or_pruned_source_rejects_stale_snapshot() {
    for prune in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let (store, mut source, request) = setup(&root);
        if prune {
            store
                .immediate_transaction(|tx| {
                    tx.connection()
                        .execute(
                            "DELETE FROM workflow_runtime_snapshots WHERE session_id='source'",
                            [],
                        )
                        .unwrap();
                    Ok(())
                })
                .unwrap();
        } else {
            source.variables = json!({"changed": true});
            store.save(&source).unwrap();
        }
        assert!(store.commit_rerun(&request).is_err());
        drop(store);
        let store = open(&root);
        missing(&store, &request.destination.session_id);
        if prune {
            assert!(matches!(
                store.load(&source.session_id),
                Err(StoreError::NotFound)
            ));
        } else {
            assert_eq!(store.load(&source.session_id).unwrap(), source);
        }
    }
}

#[test]
fn corrupt_source_and_late_insert_failure_leave_no_destination() {
    for corrupt in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let (store, source, request) = setup(&root);
        store.immediate_transaction(|tx| {
            if corrupt {
                tx.connection().execute("UPDATE workflow_runtime_payloads SET payload=x'00' WHERE root_session_id='source'", []).unwrap();
            } else {
                tx.connection().execute_batch("CREATE TRIGGER reject_rerun_owner BEFORE INSERT ON workflow_execution_owners WHEN NEW.session_id='destination' BEGIN SELECT RAISE(ABORT, 'injected failure'); END;").unwrap();
            }
            Ok(())
        }).unwrap();
        assert!(store.commit_rerun(&request).is_err());
        drop(store);
        let store = open(&root);
        missing(&store, &request.destination.session_id);
        if corrupt {
            assert!(matches!(
                store.load(&source.session_id),
                Err(StoreError::DigestMismatch)
            ));
        } else {
            assert_eq!(store.load(&source.session_id).unwrap(), source);
        }
    }
}

fn ancestor_setup(
    root: &TempDir,
    ancestor_owner: &str,
) -> (SqliteStore, SessionSnapshot, SessionSnapshot, RerunCommit) {
    let store = open(root);
    let ancestor = snapshot("ancestor");
    let mut middle = snapshot("middle");
    middle.executions[0].set_imported_from(json!({"sessionId":"ancestor", "executionId":"exec", "communicationIds":{"message":"message"}}));
    let mut source = snapshot("source");
    source.executions[0].set_imported_from(json!({"sessionId":"middle", "executionId":"exec", "communicationIds":{"message":"message"}}));
    store
        .create_owned_snapshot(&ancestor, ancestor_owner, "workflow")
        .unwrap();
    store
        .create_owned_snapshot(&middle, "owner", "workflow")
        .unwrap();
    store
        .create_owned_snapshot(&source, "owner", "workflow")
        .unwrap();
    let mut request = commit(&source);
    request.expected_ancestors = vec![middle.clone(), ancestor.clone()];
    request.expected_review_receipts[0].session_id = ancestor.session_id.clone();
    (store, middle, ancestor, request)
}

#[test]
fn transitive_history_is_fenced_and_preserved_across_reopen() {
    let root = tempfile::tempdir().unwrap();
    let (store, middle, ancestor, request) = ancestor_setup(&root, "owner");
    store.commit_rerun(&request).unwrap();
    drop(store);
    let store = open(&root);
    assert_eq!(store.load(&middle.session_id).unwrap(), middle);
    assert_eq!(store.load(&ancestor.session_id).unwrap(), ancestor);
    assert_eq!(
        store.load(&request.expected_source.session_id).unwrap(),
        request.expected_source
    );
    assert_eq!(
        store.load(&request.destination.session_id).unwrap(),
        request.destination
    );
}

#[test]
fn new_review_origin_receipt_invalidates_prior_absence_witness() {
    let root = tempfile::tempdir().unwrap();
    let (store, _, ancestor, request) = ancestor_setup(&root, "owner");
    let receipt = noko_session::AcceptedReviewReceipt {
        gate_id: "gate".into(),
        workflow_digest: "workflow".into(),
        output_digest: "output".into(),
    };
    store
        .save_published_review(&ancestor, &ancestor.executions[0].execution_id, &receipt)
        .unwrap();
    drop(store);
    let reopened = open(&root);
    assert!(reopened.commit_rerun(&request).is_err());
    assert!(reopened.load(&request.destination.session_id).is_err());
}

#[test]
fn changed_or_deleted_review_origin_receipt_invalidates_present_witness() {
    for mode in ["changed", "deleted"] {
        let root = tempfile::tempdir().unwrap();
        let (store, _, ancestor, mut request) = ancestor_setup(&root, "owner");
        let receipt = noko_session::AcceptedReviewReceipt {
            gate_id: "gate".into(),
            workflow_digest: "workflow".into(),
            output_digest: "output".into(),
        };
        store
            .save_published_review(&ancestor, &ancestor.executions[0].execution_id, &receipt)
            .unwrap();
        request.expected_review_receipts[0].receipt = Some(receipt);
        let mut control = request.clone();
        control.destination.session_id = SessionId::new("receipt-control").unwrap();
        store.commit_rerun(&control).unwrap();
        store.transaction(|tx| {
            let sql = if mode == "changed" {
                "UPDATE workflow_review_receipts SET receipt_json='{\"gateId\":\"other\",\"workflowDigest\":\"workflow\",\"outputDigest\":\"output\"}' WHERE session_id='ancestor'"
            } else {
                "DELETE FROM workflow_review_receipts WHERE session_id='ancestor'"
            };
            tx.connection().execute(sql, []).map_err(|error| StoreError::Backend(error.to_string()))?;
            Ok(())
        }).unwrap();
        drop(store);
        let reopened = open(&root);
        assert_eq!(reopened.load(&ancestor.session_id).unwrap(), ancestor);
        assert!(reopened.commit_rerun(&request).is_err(), "{mode}");
        assert!(reopened.load(&request.destination.session_id).is_err());
    }
}

#[test]
fn outside_prefix_receipt_change_conflicts_after_reopen() {
    let root = tempfile::tempdir().unwrap();
    let (store, middle, ancestor, mut request) = ancestor_setup(&root, "owner");
    let receipt = noko_session::AcceptedReviewReceipt {
        gate_id: "gate".into(),
        workflow_digest: "workflow".into(),
        output_digest: "output".into(),
    };
    store
        .save_published_review(&ancestor, &ancestor.executions[0].execution_id, &receipt)
        .unwrap();
    request.expected_review_receipts[0].receipt = Some(receipt);
    request.preserve_history = false;
    request.destination.executions.clear();
    request.destination.messages.clear();
    request.selected_execution_ids.clear();
    request.review_execution_ids = vec![ExecutionId::new("exec").unwrap()];
    let mut control = request.clone();
    control.destination.session_id = SessionId::new("outside-prefix-control").unwrap();
    store.commit_rerun(&control).unwrap();
    store.transaction(|tx| {
        tx.connection().execute("UPDATE workflow_review_receipts SET receipt_json=?1 WHERE session_id='ancestor'", params!["{\"gateId\":\"changed\",\"workflowDigest\":\"workflow\",\"outputDigest\":\"output\"}"])
            .map_err(|error| StoreError::Backend(error.to_string()))?;
        Ok(())
    }).unwrap();
    drop(store);
    let reopened = open(&root);
    assert_eq!(reopened.load(&ancestor.session_id).unwrap(), ancestor);
    assert_eq!(reopened.load(&middle.session_id).unwrap(), middle);
    assert_eq!(
        reopened.load(&request.expected_source.session_id).unwrap(),
        request.expected_source
    );
    assert!(matches!(
        reopened.commit_rerun(&request),
        Err(StoreError::InvocationConflict)
    ));
    missing(&reopened, &request.destination.session_id);
}

#[test]
fn receipt_insert_failure_rolls_back_completion_and_retry_succeeds() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let mut staged = snapshot("receipt-failure");
    staged.status = SessionStatus::Running;
    staged.current_step_id = Some(StepId::new("first").unwrap());
    staged.executions[0].status = ExecutionStatus::Running;
    staged.executions[0].completed_at = None;
    store.save(&staged).unwrap();
    let mut completed = staged.clone();
    completed.status = SessionStatus::Completed;
    completed.current_step_id = None;
    completed.executions[0].status = ExecutionStatus::Completed;
    completed.executions[0].completed_at = Some(Utc.timestamp_opt(2, 0).unwrap());
    let receipt = noko_session::AcceptedReviewReceipt {
        gate_id: "gate".into(),
        workflow_digest: "workflow".into(),
        output_digest: "output".into(),
    };
    store.transaction(|tx| { tx.connection().execute_batch("CREATE TRIGGER fail_review BEFORE INSERT ON workflow_review_receipts BEGIN SELECT RAISE(ABORT, 'injected receipt failure'); END;").map_err(|e| StoreError::Backend(e.to_string())) }).unwrap();
    assert!(
        store
            .save_published_review(&completed, &completed.executions[0].execution_id, &receipt)
            .is_err()
    );
    drop(store);
    let store = open(&root);
    assert_eq!(store.load(&staged.session_id).unwrap(), staged);
    assert_eq!(
        store
            .review_receipt(&staged.session_id, &staged.executions[0].execution_id)
            .unwrap(),
        None
    );
    store
        .transaction(|tx| {
            tx.connection()
                .execute_batch("DROP TRIGGER fail_review")
                .map_err(|e| StoreError::Backend(e.to_string()))
        })
        .unwrap();
    store
        .save_published_review(&completed, &completed.executions[0].execution_id, &receipt)
        .unwrap();
    drop(store);
    let store = open(&root);
    assert_eq!(store.load(&completed.session_id).unwrap(), completed);
    assert_eq!(
        store
            .review_receipt(&completed.session_id, &completed.executions[0].execution_id)
            .unwrap(),
        Some(receipt)
    );
}

#[test]
fn publication_context_preserves_cancellation_without_issuing_receipt() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let original = snapshot("cancelled-review");
    let execution = original.executions[0].execution_id.clone();
    let receipt = noko_session::AcceptedReviewReceipt {
        gate_id: "gate".into(),
        workflow_digest: "workflow".into(),
        output_digest: "output".into(),
    };
    let mut cancelled = original.clone();
    cancelled.status = SessionStatus::Cancelled;
    cancelled.failure_kind = Some(noko_session::FailureKind::Cancelled);
    store
        .immediate_transaction(|tx| {
            let publication = noko_store_sqlite::session::ReviewPublication::Receipt {
                snapshot: &original,
                execution: &execution,
                receipt: &receipt,
            };
            noko_store_sqlite::session::save_with_review_publication(
                tx,
                &cancelled,
                true,
                Some(&publication),
            )
        })
        .unwrap();
    drop(store);
    let reopened = open(&root);
    assert_eq!(reopened.load(&original.session_id).unwrap(), cancelled);
    assert_eq!(
        reopened
            .review_receipt(&original.session_id, &execution)
            .unwrap(),
        None
    );
}

#[test]
fn explicit_publication_does_not_contaminate_disjoint_save() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let published = snapshot("published");
    let unrelated = snapshot("unrelated");
    let execution = &published.executions[0].execution_id;
    let receipt = noko_session::AcceptedReviewReceipt {
        gate_id: "gate".into(),
        workflow_digest: "workflow".into(),
        output_digest: "output".into(),
    };
    let publication = noko_store_sqlite::session::ReviewPublication::Receipt {
        snapshot: &published,
        execution,
        receipt: &receipt,
    };
    store
        .transaction(|tx| {
            noko_store_sqlite::session::save(tx, &unrelated)?;
            noko_store_sqlite::session::save_with_review_publication(
                tx,
                &published,
                false,
                Some(&publication),
            )
        })
        .unwrap();
    assert_eq!(
        store
            .review_receipt(&published.session_id, execution)
            .unwrap(),
        Some(receipt)
    );
    assert_eq!(
        store
            .review_receipt(&unrelated.session_id, execution)
            .unwrap(),
        None
    );
    assert_eq!(store.load(&unrelated.session_id).unwrap(), unrelated);
}

#[test]
fn missing_legacy_receipt_table_reads_as_absent() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    store.transaction(|tx| {
        tx.connection().execute_batch("DROP TRIGGER workflow_review_receipt_delete; DROP TABLE workflow_review_receipts;").map_err(|e| StoreError::Backend(e.to_string()))
    }).unwrap();
    assert_eq!(
        store
            .review_receipt(
                &SessionId::new("legacy").unwrap(),
                &ExecutionId::new("review").unwrap()
            )
            .unwrap(),
        None
    );
    drop(store);
    let reopened = open(&root);
    assert_eq!(
        reopened
            .review_receipt(
                &SessionId::new("legacy").unwrap(),
                &ExecutionId::new("review").unwrap()
            )
            .unwrap(),
        None
    );
}

#[test]
fn ordinary_review_read_set_fences_transitive_origins_across_reopen() {
    for mode in ["valid", "changed", "missing", "duplicate"] {
        let root = tempfile::tempdir().unwrap();
        let (store, _, mut ancestor, mut request) = ancestor_setup(&root, "owner");
        request.preserve_history = false;
        request.destination.executions.clear();
        request.destination.messages.clear();
        request.selected_execution_ids.clear();
        request.review_execution_ids = vec![ExecutionId::new("exec").unwrap()];
        match mode {
            "changed" => {
                ancestor.variables = json!({"changed": true});
                store.save(&ancestor).unwrap();
            }
            "missing" => {
                request.expected_ancestors.pop();
            }
            "duplicate" => request
                .review_execution_ids
                .push(ExecutionId::new("exec").unwrap()),
            _ => {}
        }
        drop(store);
        let store = open(&root);
        let result = store.commit_rerun(&request);
        if mode == "valid" {
            result.unwrap();
            drop(store);
            assert_eq!(
                open(&root).load(&request.destination.session_id).unwrap(),
                request.destination
            );
        } else {
            assert!(result.is_err(), "{mode} must fail");
            assert!(store.load(&request.destination.session_id).is_err());
        }
    }
}

#[test]
fn transitive_ancestor_change_prune_and_owner_denial_fail_before_creation() {
    for mode in ["change", "prune", "owner"] {
        let root = tempfile::tempdir().unwrap();
        let (store, _, mut ancestor, request) =
            ancestor_setup(&root, if mode == "owner" { "other" } else { "owner" });
        if mode == "change" {
            ancestor.variables = json!({"changed": true});
            store.save(&ancestor).unwrap();
        } else if mode == "prune" {
            store
                .immediate_transaction(|tx| {
                    tx.connection()
                        .execute(
                            "DELETE FROM workflow_runtime_snapshots WHERE session_id='ancestor'",
                            [],
                        )
                        .unwrap();
                    Ok(())
                })
                .unwrap();
        }
        assert!(store.commit_rerun(&request).is_err(), "{mode}");
        drop(store);
        missing(&open(&root), &request.destination.session_id);
    }
}

#[test]
fn incomplete_extraneous_cyclic_and_mismatched_evidence_is_rejected() {
    for mode in [
        "missing",
        "extra",
        "mismatched_link",
        "duplicate",
        "cycle",
        "workflow",
        "malformed",
        "lineage",
        "omitted_selection",
        "unproven_execution",
    ] {
        let root = tempfile::tempdir().unwrap();
        let (store, mut middle, mut ancestor, mut request) = ancestor_setup(&root, "owner");
        match mode {
            "missing" => {
                request.expected_ancestors.pop();
            }
            "extra" => {
                let extra = snapshot("extra");
                store
                    .create_owned_snapshot(&extra, "owner", "workflow")
                    .unwrap();
                request.expected_ancestors.push(extra);
            }
            "mismatched_link" => {
                ancestor.executions[0].accepted_output = Some(json!({"output": "changed"}));
                store.save(&ancestor).unwrap();
                request.expected_ancestors[1] = ancestor;
            }
            "duplicate" => request.expected_ancestors.push(ancestor.clone()),
            "cycle" => {
                ancestor.executions[0].set_imported_from(json!({"sessionId":"middle", "executionId":"exec", "communicationIds":{"message":"message"}}));
                store.save(&ancestor).unwrap();
                request.expected_ancestors[1] = ancestor;
            }
            "workflow" => {
                middle.workflow_id = WorkflowId::new("different").unwrap();
                store.save(&middle).unwrap();
                request.expected_ancestors[0] = middle;
            }
            "malformed" => {
                middle.executions[0].set_imported_from(json!({"sessionId":"ancestor"}));
                store.save(&middle).unwrap();
                request.expected_ancestors[0] = middle;
            }
            "lineage" => {
                request
                    .destination
                    .recovery_lineage
                    .as_mut()
                    .unwrap()
                    .source_session_id = Some("wrong".into())
            }
            "omitted_selection" => request.selected_execution_ids.clear(),
            "unproven_execution" => {
                let mut unproven = request.destination.executions[0].clone();
                unproven.execution_id = ExecutionId::new("unproven").unwrap();
                unproven.metadata = json!({});
                request.destination.executions.push(unproven);
            }
            _ => unreachable!(),
        }
        assert!(store.commit_rerun(&request).is_err(), "{mode}");
        drop(store);
        missing(&open(&root), &request.destination.session_id);
    }
}

#[test]
fn legacy_execution_without_provenance_loads_after_reopen() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let source = snapshot("legacy");
    store
        .create_owned_snapshot(&source, "owner", "workflow")
        .unwrap();
    drop(store);
    let loaded = open(&root).load(&source.session_id).unwrap();
    assert_eq!(loaded, source);
    assert!(
        loaded.executions[0]
            .imported_execution_source()
            .unwrap()
            .is_none()
    );
}

#[test]
fn transient_finalization_token_is_not_part_of_history_equivalence() {
    let root = tempfile::tempdir().unwrap();
    let (store, _, mut ancestor, mut request) = ancestor_setup(&root, "owner");
    ancestor.executions[0].accepted_output =
        Some(json!({"output": 1, "runtimeFinalizationToken": "transient"}));
    store.save(&ancestor).unwrap();
    request.expected_ancestors[1] = ancestor;
    store.commit_rerun(&request).unwrap();
    drop(store);
    assert_eq!(
        open(&root).load(&request.destination.session_id).unwrap(),
        request.destination
    );
}

#[test]
fn empty_prefix_uses_explicit_preserve_history_lineage_policy() {
    for preserve in [true, false] {
        let root = tempfile::tempdir().unwrap();
        let (store, _, mut request) = setup(&root);
        request.preserve_history = preserve;
        request.selected_execution_ids.clear();
        request.destination.executions.clear();
        request.destination.messages.clear();
        request.destination.parent_session_id = Some(SessionId::new("unrelated-parent").unwrap());
        request.destination.root_session_id = SessionId::new("unrelated-root").unwrap();
        let lineage = request.destination.recovery_lineage.as_mut().unwrap();
        lineage.parent_session_id = Some("unrelated-parent".into());
        lineage.root_session_id = Some("unrelated-root".into());
        if preserve {
            assert!(store.commit_rerun(&request).is_err());
            missing(&store, &request.destination.session_id);
            request.destination.parent_session_id =
                Some(request.expected_source.session_id.clone());
            request.destination.root_session_id = request.expected_source.root_session_id.clone();
            let lineage = request.destination.recovery_lineage.as_mut().unwrap();
            lineage.parent_session_id = Some(request.expected_source.session_id.to_string());
            lineage.root_session_id = Some(request.expected_source.root_session_id.to_string());
        }
        store.commit_rerun(&request).unwrap();
        drop(store);
        assert_eq!(
            open(&root).load(&request.destination.session_id).unwrap(),
            request.destination
        );
    }
}

#[test]
fn destination_rejects_unproven_or_privileged_history() {
    for mode in ["token", "duplicate_execution", "unproven_message"] {
        let root = tempfile::tempdir().unwrap();
        let (store, _, mut request) = setup(&root);
        match mode {
            "token" => {
                request.destination.executions[0].accepted_output =
                    Some(json!({"output": 1, "runtimeFinalizationToken": "secret"}))
            }
            "duplicate_execution" => request
                .destination
                .executions
                .push(request.destination.executions[0].clone()),
            "unproven_message" => {
                let mut extra = request.destination.messages[0].clone();
                extra.communication_id = CommunicationId::new("extra").unwrap();
                extra.source_step_execution_id = ExecutionId::new("unproven").unwrap();
                request.destination.messages.push(extra);
            }
            _ => unreachable!(),
        }
        assert!(store.commit_rerun(&request).is_err(), "{mode}");
        drop(store);
        missing(&open(&root), &request.destination.session_id);
    }
}

#[test]
fn explicit_recovery_family_must_match_snapshot_but_optional_fields_may_be_absent() {
    for mode in ["parent", "root", "optional"] {
        let root = tempfile::tempdir().unwrap();
        let (store, _, mut request) = setup(&root);
        let lineage = request.destination.recovery_lineage.as_mut().unwrap();
        match mode {
            "parent" => lineage.parent_session_id = Some("wrong-parent".into()),
            "root" => lineage.root_session_id = Some("wrong-root".into()),
            "optional" => {
                lineage.parent_session_id = None;
                lineage.root_session_id = None;
            }
            _ => unreachable!(),
        }
        if mode == "optional" {
            store.commit_rerun(&request).unwrap();
        } else {
            assert!(store.commit_rerun(&request).is_err(), "{mode}");
        }
        drop(store);
        let reopened = open(&root);
        if mode == "optional" {
            assert_eq!(
                reopened.load(&request.destination.session_id).unwrap(),
                request.destination
            );
        } else {
            missing(&reopened, &request.destination.session_id);
        }
    }
}

#[test]
fn distinct_origins_require_distinct_destination_execution_ids() {
    for collision in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let (store, mut source, mut request) = setup(&root);
        source.messages.clear();
        let mut second = source.executions[0].clone();
        second.execution_id = ExecutionId::new("exec-2").unwrap();
        source.executions.push(second);
        store.save(&source).unwrap();
        request.expected_source = source;
        request
            .expected_review_receipts
            .push(noko_session::ReviewReceiptBinding {
                session_id: request.expected_source.session_id.clone(),
                execution_id: ExecutionId::new("exec-2").unwrap(),
                receipt: None,
            });
        request.destination.messages.clear();
        request.destination.executions[0].execution_id = ExecutionId::new("import-1").unwrap();
        request.destination.executions[0].set_imported_from(json!({
            "sessionId": "source", "executionId": "exec", "communicationIds": {}
        }));
        let mut second_import = request.destination.executions[0].clone();
        second_import.execution_id = ExecutionId::new("import-2").unwrap();
        second_import.set_imported_from(json!({
            "sessionId": "source", "executionId": "exec-2", "communicationIds": {}
        }));
        request.destination.executions.push(second_import);
        request
            .selected_execution_ids
            .push(ExecutionId::new("exec-2").unwrap());
        if collision {
            request.destination.executions[1].execution_id =
                request.destination.executions[0].execution_id.clone();
            assert!(store.commit_rerun(&request).is_err());
        } else {
            store.commit_rerun(&request).unwrap();
        }
        drop(store);
        let reopened = open(&root);
        if collision {
            missing(&reopened, &request.destination.session_id);
        } else {
            assert_eq!(
                reopened.load(&request.destination.session_id).unwrap(),
                request.destination
            );
        }
    }
}

#[test]
fn ordinary_rerun_fences_source_and_rejects_forged_carried_messages() {
    let root = tempfile::tempdir().unwrap();
    let (store, source, mut request) = setup(&root);
    request.preserve_history = false;
    request.selected_execution_ids.clear();
    request.destination.executions.clear();
    request.destination.parent_session_id = None;
    request.destination.root_session_id = request.destination.session_id.clone();
    let mut forged = request.clone();
    forged.destination.messages[0].payload = json!({"forged": true});
    assert!(store.commit_rerun(&forged).is_err());
    missing(&store, &request.destination.session_id);
    let mut changed = source.clone();
    changed.variables = json!({"changed":true});
    store.save(&changed).unwrap();
    assert!(store.commit_rerun(&request).is_err());
    missing(&store, &request.destination.session_id);
    request.expected_source = changed;
    store.commit_rerun(&request).unwrap();
    assert_eq!(
        store.load(&request.destination.session_id).unwrap(),
        request.destination
    );
}
