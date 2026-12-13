use chrono::Utc;
use noko_session::{
    ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus, StepExecution,
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{
    SqliteStore,
    definition_apply::{DefinitionApplyIntent, DefinitionApplySettlement},
    schema,
};
use noko_workflow::model::{NodeId, StepId, WorkflowId};

fn fixture() -> (SessionSnapshot, DefinitionApplyIntent, serde_json::Value) {
    let now = Utc::now();
    let id = SessionId::new("session").unwrap();
    let execution_id = ExecutionId::new("execution").unwrap();
    let step = StepId::new("apply").unwrap();
    let execution = StepExecution {
        execution_id: execution_id.clone(),
        step_id: step.clone(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Running,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: serde_json::json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: now,
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: serde_json::json!({}),
    };
    let snap = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(step.clone()),
        created_at: now,
        updated_at: now,
        executions: vec![execution],
        messages: vec![],
        variables: serde_json::json!({}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
    };
    let mut ctx = ring::digest::Context::new(&ring::digest::SHA256);
    for value in [id.as_str(), execution_id.as_str()] {
        ctx.update(&(value.len() as u64).to_be_bytes());
        ctx.update(value.as_bytes());
    }
    let op = ctx
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let intent = DefinitionApplyIntent {
        owner: "owner".into(),
        session_id: id,
        execution_id,
        step_id: step,
        operation_id: op,
        origin_id: "origin".into(),
        base_revision: "base".into(),
        registry_digest: "tree".into(),
        new_revision: "next".into(),
        context_sha256: "a".repeat(64),
        proposal_sha256: "b".repeat(64),
        request_sha256: "c".repeat(64),
    };
    let admission = serde_json::json!({"version":3,"workflowSource":{"originId":"origin","definitionRevision":"base","mutableRegistryDigest":"tree"}});
    (snap, intent, admission)
}

#[test]
fn durable_replay_settlement_and_deletion() {
    let dir = tempfile::tempdir().unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store =
        SqliteStore::from_database(schema::open(&dir.path().canonicalize().unwrap()).unwrap());
    let (mut snap, intent, admission) = fixture();
    store
        .create_owned_snapshot_with_admission(&snap, "owner", "workflow", &admission)
        .unwrap();
    assert_eq!(
        store.begin_definition_apply(&intent).unwrap(),
        store.begin_definition_apply(&intent).unwrap()
    );
    drop(store);
    let store =
        SqliteStore::from_database(schema::open(&dir.path().canonicalize().unwrap()).unwrap());
    assert_eq!(
        store
            .definition_apply(&snap.session_id, "owner")
            .unwrap()
            .unwrap()
            .intent,
        intent
    );
    let mut drift = intent.clone();
    drift.request_sha256 = "d".repeat(64);
    assert!(store.begin_definition_apply(&drift).is_err());
    let committed = DefinitionApplySettlement::Committed {
        new_revision: "next".into(),
    };
    store.fence_definition_apply(&intent, "tx").unwrap();
    assert_eq!(
        store
            .settle_fenced_definition_apply(&intent, "tx", &committed)
            .unwrap(),
        store
            .settle_fenced_definition_apply(&intent, "tx", &committed)
            .unwrap()
    );
    assert!(
        store
            .settle_definition_apply(
                &intent,
                &DefinitionApplySettlement::Rejected {
                    reason: "conflict".into()
                }
            )
            .is_err()
    );
    snap.status = SessionStatus::Completed;
    store
        .transaction(|tx| {
            use noko_session::store::RuntimeTx;
            tx.save_snapshot_tx(&snap)?;
            let n: i64 = tx
                .connection()
                .query_row(
                    "SELECT count(*) FROM workflow_definition_apply_receipts",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(n, 1);
            noko_store_sqlite::payload::delete_family(tx, &[snap.session_id.clone()])?;
            Ok(())
        })
        .unwrap();
    store
        .transaction(|tx| {
            let n: i64 = tx
                .connection()
                .query_row(
                    "SELECT count(*) FROM workflow_definition_apply_receipts",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(n, 0);
            Ok(())
        })
        .unwrap();
}

#[test]
fn rejects_forgery_drift_nested_and_stale_execution() {
    for case in 0..10 {
        let dir = tempfile::tempdir().unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&dir.path().canonicalize().unwrap()).unwrap());
        let (mut snap, mut intent, mut admission) = fixture();
        match case {
            0 => intent.owner = "wrong".into(),
            1 => intent.operation_id = "f".repeat(64),
            2 => admission["workflowSource"]["mutableRegistryDigest"] = "other".into(),
            3 => snap.parent_session_id = Some(SessionId::new("parent").unwrap()),
            4 => snap.executions[0].attempt = 2,
            5 => snap.current_step_id = Some(StepId::new("other").unwrap()),
            6 => intent.step_id = StepId::new("other").unwrap(),
            7 => snap.executions[0].status = ExecutionStatus::Completed,
            8 => admission["workflowSource"]["originId"] = "other".into(),
            _ => admission["workflowSource"]["definitionRevision"] = "other".into(),
        }
        store
            .create_owned_snapshot_with_admission(&snap, "owner", "workflow", &admission)
            .unwrap();
        assert!(
            store.begin_definition_apply(&intent).is_err(),
            "case {case}"
        );
    }
}

#[test]
fn legacy_reopen_and_reentrant_execution() {
    use noko_session::store::SessionStore;
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let (mut snap, intent, admission) = fixture();
    store
        .create_owned_snapshot_with_admission(&snap, "owner", "workflow", &admission)
        .unwrap();
    store.transaction(|tx| {
        tx.connection().execute_batch("DROP TRIGGER workflow_definition_apply_delete; DROP TRIGGER workflow_definition_apply_immutable; DROP TRIGGER workflow_definition_apply_snapshot_guard; DROP TABLE workflow_definition_apply_fences; DROP TABLE workflow_definition_apply_receipts").unwrap();
        Ok(())
    }).unwrap();
    drop(store);
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    assert!(
        store
            .definition_apply(&snap.session_id, "owner")
            .unwrap()
            .is_none()
    );
    store.begin_definition_apply(&intent).unwrap();
    let mut next = snap.executions[0].clone();
    next.execution_id = ExecutionId::new("second").unwrap();
    snap.executions.push(next);
    store.save(&snap).unwrap();
    assert!(store.begin_definition_apply(&intent).is_err());
    let mut reentrant = intent.clone();
    reentrant.execution_id = ExecutionId::new("second").unwrap();
    let mut ctx = ring::digest::Context::new(&ring::digest::SHA256);
    for value in [
        reentrant.session_id.as_str(),
        reentrant.execution_id.as_str(),
    ] {
        ctx.update(&(value.len() as u64).to_be_bytes());
        ctx.update(value.as_bytes());
    }
    reentrant.operation_id = ctx
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    assert!(store.begin_definition_apply(&reentrant).is_err());
    let rejected = DefinitionApplySettlement::Rejected {
        reason: "definition_conflict".into(),
    };
    assert_eq!(
        store.settle_definition_apply(&intent, &rejected).unwrap(),
        store.settle_definition_apply(&intent, &rejected).unwrap()
    );
    assert!(
        store
            .settle_definition_apply(
                &intent,
                &DefinitionApplySettlement::Rejected {
                    reason: "other".into()
                }
            )
            .is_err()
    );
}

#[test]
fn cancellation_blocks_begin() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store =
        SqliteStore::from_database(schema::open(&dir.path().canonicalize().unwrap()).unwrap());
    let (snap, intent, admission) = fixture();
    store
        .create_owned_snapshot_with_admission(&snap, "owner", "workflow", &admission)
        .unwrap();
    store
        .transaction(|tx| {
            tx.connection()
                .execute(
                    "INSERT INTO work_cancellations(session_id,pending) VALUES (?1,1)",
                    params![snap.session_id.as_str()],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    assert!(store.begin_definition_apply(&intent).is_err());
}

#[test]
fn recovery_settlement_rechecks_after_receipt_read() {
    use noko_session::store::SessionStore;
    use std::os::unix::fs::PermissionsExt;
    for case in 0..5 {
        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&dir.path().canonicalize().unwrap()).unwrap());
        let (mut snap, intent, admission) = fixture();
        store
            .create_owned_snapshot_with_admission(&snap, "owner", "workflow", &admission)
            .unwrap();
        store.begin_definition_apply(&intent).unwrap();
        // Model the registry receipt read after the initial authentication.
        let observed = store
            .definition_apply(&snap.session_id, "owner")
            .unwrap()
            .unwrap();
        let committed = DefinitionApplySettlement::Committed {
            new_revision: "next".into(),
        };
        match case {
            0 => store
                .transaction(|tx| {
                    tx.connection()
                        .execute(
                            "INSERT INTO work_cancellations(session_id,pending) VALUES (?1,1)",
                            params![snap.session_id.as_str()],
                        )
                        .unwrap();
                    Ok(())
                })
                .unwrap(),
            1 => {
                snap.current_step_id = Some(StepId::new("other").unwrap());
                store.save(&snap).unwrap();
            }
            2 => {
                let mut next = snap.executions[0].clone();
                next.execution_id = ExecutionId::new("second").unwrap();
                snap.executions.push(next);
                store.save(&snap).unwrap();
            }
            3 => {
                snap.status = SessionStatus::Cancelled;
                store.save(&snap).unwrap();
            }
            _ => (),
        }
        let mut binding = observed.intent.clone();
        if case == 4 {
            binding.owner = "foreign".into();
        }
        assert!(
            store
                .settle_definition_apply_recovery(&binding, &committed)
                .is_err(),
            "case {case}"
        );
        assert!(
            store
                .definition_apply(&snap.session_id, "owner")
                .unwrap()
                .unwrap()
                .settlement
                .is_none()
        );
    }
}

#[test]
fn fence_orders_cancellation_and_preserves_settlement() {
    use noko_session::store::SessionStore;
    use std::os::unix::fs::PermissionsExt;
    for cancel_first in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = dir.path().canonicalize().unwrap();
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        let (mut snap, intent, admission) = fixture();
        store
            .create_owned_snapshot_with_admission(&snap, "owner", "workflow", &admission)
            .unwrap();
        store.begin_definition_apply(&intent).unwrap();
        if !cancel_first {
            store.fence_definition_apply(&intent, "tx").unwrap();
            store.transaction(|tx| {
                assert!(tx.connection().execute("UPDATE workflow_definition_apply_fences SET transaction_id='changed'", []).is_err());
                assert!(tx.connection().execute("DELETE FROM workflow_definition_apply_fences", []).is_err());
                Ok(())
            }).unwrap();
            store.fence_definition_apply(&intent, "tx").unwrap();
            assert!(store.fence_definition_apply(&intent, "other").is_err());
            assert!(
                store
                    .reject_unfenced_definition_apply(&intent, "conflict")
                    .is_err()
            );
            assert!(
                store
                    .transaction(|tx| noko_store_sqlite::payload::delete_family(
                        tx,
                        &[snap.session_id.clone()]
                    ))
                    .is_err()
            );
        }
        store
            .transaction(|tx| {
                tx.connection()
                    .execute(
                        "INSERT INTO work_cancellations(session_id,pending) VALUES (?1,1)",
                        params![snap.session_id.as_str()],
                    )
                    .unwrap();
                Ok(())
            })
            .unwrap();
        if cancel_first {
            assert!(store.fence_definition_apply(&intent, "tx").is_err());
            store
                .reject_unfenced_definition_apply(&intent, "conflict")
                .unwrap();
            assert!(store.fence_definition_apply(&intent, "tx").is_err());
        } else {
            drop(store);
            let store = SqliteStore::from_database(schema::open(&path).unwrap());
            assert_eq!(
                store
                    .definition_apply(&snap.session_id, "owner")
                    .unwrap()
                    .unwrap()
                    .fence
                    .as_deref(),
                Some("tx")
            );
            snap.status = SessionStatus::Cancelled;
            store.save(&snap).unwrap();
            let committed = DefinitionApplySettlement::Committed {
                new_revision: "next".into(),
            };
            assert!(
                store
                    .settle_fenced_definition_apply(&intent, "other", &committed)
                    .is_err()
            );
            let mut foreign = intent.clone();
            foreign.owner = "foreign".into();
            assert!(
                store
                    .settle_fenced_definition_apply(&foreign, "tx", &committed)
                    .is_err()
            );
            store
                .settle_fenced_definition_apply(&intent, "tx", &committed)
                .unwrap();
            store
                .transaction(|tx| {
                    noko_store_sqlite::payload::delete_family(tx, &[snap.session_id.clone()])
                })
                .unwrap();
        }
    }
}

#[test]
fn fence_rejects_settled_and_superseded_intents() {
    use noko_session::store::SessionStore;
    use std::os::unix::fs::PermissionsExt;
    for supersede in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&dir.path().canonicalize().unwrap()).unwrap());
        let (mut snap, intent, admission) = fixture();
        store
            .create_owned_snapshot_with_admission(&snap, "owner", "workflow", &admission)
            .unwrap();
        store.begin_definition_apply(&intent).unwrap();
        let committed = DefinitionApplySettlement::Committed {
            new_revision: "next".into(),
        };
        assert!(store.settle_definition_apply(&intent, &committed).is_err());
        if supersede {
            let mut next = snap.executions[0].clone();
            next.execution_id = ExecutionId::new("second").unwrap();
            snap.executions.push(next);
            store.save(&snap).unwrap();
        } else {
            store
                .reject_unfenced_definition_apply(&intent, "conflict")
                .unwrap();
        }
        assert!(store.fence_definition_apply(&intent, "tx").is_err());
    }
}

#[test]
fn local_operator_binding_and_running_session_regression() {
    use noko_session::{
        CommunicationId, MessageDeliveryKind, MessageLifecycleStatus, WorkflowMessage,
    };
    let dir = tempfile::tempdir().unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store =
        SqliteStore::from_database(schema::open(&dir.path().canonicalize().unwrap()).unwrap());
    let (mut snap, mut intent, admission) = fixture();
    // The pre-existing running-session path still accepts its original operation ID.
    store
        .create_owned_snapshot_with_admission(&snap, "owner", "workflow", &admission)
        .unwrap();
    assert!(
        store
            .begin_local_definition_apply(&intent, "owner")
            .is_err()
    );
    assert!(store.begin_definition_apply(&intent).is_ok());

    let dir2 = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir2.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let local =
        SqliteStore::from_database(schema::open(&dir2.path().canonicalize().unwrap()).unwrap());
    snap.status = SessionStatus::Failed;
    snap.executions[0].status = ExecutionStatus::Failed;
    let make_execution = |name: &str, payload: serde_json::Value, digest: &str| {
        let mut e = snap.executions[0].clone();
        e.execution_id = ExecutionId::new(name).unwrap();
        e.step_id = StepId::new(name).unwrap();
        e.status = ExecutionStatus::Completed;
        e.output_digest = Some(digest.to_owned());
        e.accepted_output = Some(payload);
        e
    };
    let context = serde_json::json!({"context": {"y": 2, "b": 1}, "a": 0});
    let proposal = serde_json::json!({"proposal": {"y": 2, "b": 1}, "a": 0});
    let context_digest = "537337e8af71cf48a46a26b39be26d501bd17bff48eac4a680e5ae26bad57497";
    let proposal_digest = "79cd9641a6fa7e02fdb06f12982f0786c5c3485942e2e87ec4c055726fdd3ce3";
    let ctx_exec = make_execution("context", context.clone(), context_digest);
    let prop_exec = make_execution("proposer", proposal.clone(), proposal_digest);
    snap.executions.insert(0, prop_exec);
    snap.executions.insert(0, ctx_exec);
    let message = |id: &str, from: &str, to: &str, payload| WorkflowMessage {
        communication_id: CommunicationId::new(id).unwrap(),
        from_step_id: StepId::new(from).unwrap(),
        to_step_id: StepId::new(to).unwrap(),
        source_step_execution_id: ExecutionId::new(from).unwrap(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Direct,
        payload,
        created_order: 0,
        created_at: Utc::now(),
        transition_condition: None,
    };
    snap.messages = vec![
        message("one", "context", "proposer", context.clone()),
        message("two", "proposer", "apply", proposal.clone()),
    ];
    let hash = |v: &serde_json::Value| {
        ring::digest::digest(&ring::digest::SHA256, &serde_json::to_vec(v).unwrap())
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>()
    };
    intent.context_sha256 = context_digest.to_owned();
    intent.proposal_sha256 = proposal_digest.to_owned();
    let derived = hash(&serde_json::json!([
        intent.session_id,
        "proposer",
        intent.context_sha256,
        intent.proposal_sha256,
        intent.base_revision
    ]));
    intent.operation_id = format!("cs-{}", &derived[..32]);
    local
        .create_owned_snapshot_with_admission(&snap, "owner", "workflow", &admission)
        .unwrap();
    assert!(local.begin_definition_apply(&intent).is_err());
    assert!(
        local
            .begin_local_definition_apply(&intent, "other")
            .is_err()
    );
    let mut forged = intent.clone();
    forged.operation_id = "cs-forged".into();
    assert!(
        local
            .begin_local_definition_apply(&forged, "owner")
            .is_err()
    );
    assert_eq!(
        local
            .begin_local_definition_apply(&intent, "owner")
            .unwrap(),
        local
            .begin_local_definition_apply(&intent, "owner")
            .unwrap()
    );
    local
        .fence_local_definition_apply(&intent, "owner", "tx")
        .unwrap();
    assert!(
        local
            .reject_unfenced_local_definition_apply(&intent, "owner", "definition_conflict")
            .is_err()
    );
    let result = DefinitionApplySettlement::Committed {
        new_revision: intent.new_revision.clone(),
    };
    assert_eq!(
        local
            .settle_fenced_local_definition_apply(&intent, "owner", "tx", &result)
            .unwrap(),
        local
            .settle_fenced_local_definition_apply(&intent, "owner", "tx", &result)
            .unwrap()
    );
}
