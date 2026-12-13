use super::*;
use chrono::Utc;
use noko_session::{SessionStatus, StepExecution};
use noko_sqlitex::turso::Connection;
use noko_sqlitex::turso::params;
use noko_workflow::model::{
    WorkflowId,
    ids::{NodeId, StepId},
};

fn fixture() -> (SessionSnapshot, GitAttemptRequest) {
    let id = SessionId::new("session").unwrap();
    let execution = ExecutionId::new("execution").unwrap();
    let now = Utc::now();
    let snap = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(StepId::new("step").unwrap()),
        created_at: now,
        updated_at: now,
        executions: vec![StepExecution {
            execution_id: execution.clone(),
            step_id: StepId::new("step").unwrap(),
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
        }],
        messages: vec![],
        variables: serde_json::json!({}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
    };
    let request = GitAttemptRequest {
        session_id: id,
        execution_id: execution,
        workflow_id: "workflow".into(),
        step_id: "step".into(),
        node_id: "node".into(),
        route: noko_session::GitRoute::Commit,
        capability_digest: "a".repeat(64),
    };
    (snap, request)
}
fn schemas(conn: &Connection) {
    for schema in [
        session::SCHEMA,
        crate::journal::SCHEMA,
        crate::auxiliary::SCHEMA,
        SCHEMA,
    ] {
        conn.execute_batch(schema).unwrap();
    }
}
#[test]
fn exact_binding_reopen_and_settlement_rollback() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db");
    let (snap, r) = fixture();
    let mut db = crate::test_db::TestDb::open(&path).unwrap();
    schemas(&db);
    db.execute_batch("PRAGMA journal_mode=WAL").unwrap();
    {
        let t = db.transaction().unwrap();
        let tx = Tx::new(&t);
        session::create_owned(&tx, &snap, "owner", "authored-name").unwrap();
        assert!(stage(&tx, &r, "foreign").is_err());
        let mut wrong = r.clone();
        wrong.step_id = "wrong".into();
        assert!(stage(&tx, &wrong, "owner").is_err());
        wrong = r.clone();
        wrong.node_id = "wrong".into();
        assert!(stage(&tx, &wrong, "owner").is_err());
        let record = stage(&tx, &r, "owner").unwrap();
        assert_eq!(record.ordinal, 1);
        assert!(stage(&tx, &r, "owner").is_err());
        t.commit().unwrap();
    }
    drop(db);
    let mut db = crate::test_db::TestDb::open(&path).unwrap();
    {
        let t = db.transaction().unwrap();
        let tx = Tx::new(&t);
        let record = reentry(&tx, &r, "owner").unwrap();
        let mut wrong = r.clone();
        wrong.route = noko_session::GitRoute::Push;
        assert!(reentry(&tx, &wrong, "owner").is_err());
        let mut invalid = snap.clone();
        invalid.root_session_id = SessionId::new("wrong").unwrap();
        assert!(
            settle(
                &tx,
                &record,
                "owner",
                &snap,
                &invalid,
                &GitDisposition::NoEffect
            )
            .is_err()
        );
        assert_eq!(reentry(&tx, &r, "owner").unwrap(), record);
        settle(
            &tx,
            &record,
            "owner",
            &snap,
            &snap,
            &GitDisposition::NoEffect,
        )
        .unwrap();
        assert!(reentry(&tx, &r, "owner").is_err());
        drop(t);
    }
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    assert!(reentry(&tx, &r, "owner").is_ok());
}
#[test]
fn recovery_adoption_and_settlement_are_fenced_and_atomic() {
    let mut db = crate::test_db::TestDb::open_in_memory().unwrap();
    schemas(&db);
    let (snap, request) = fixture();
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    session::create_owned(&tx, &snap, "owner", "workflow").unwrap();
    let record = stage(&tx, &request, "owner").unwrap();
    let mut changed = record.clone();
    changed.binding.capability_digest = "b".repeat(64);
    assert!(adopt_recovery(&tx, &changed, &snap, "owner", "workflow", None, "g1").is_err());
    assert!(adopt_recovery(&tx, &record, &snap, "other", "workflow", None, "g1").is_err());
    let mut wrong = snap.clone();
    wrong.root_session_id = SessionId::new("other").unwrap();
    assert!(adopt_recovery(&tx, &record, &wrong, "owner", "workflow", None, "g1").is_err());
    tx.connection().execute_batch("CREATE TRIGGER fail_claim BEFORE INSERT ON workflow_session_claims BEGIN SELECT RAISE(ABORT, 'injected'); END;").unwrap();
    assert!(adopt_recovery(&tx, &record, &snap, "owner", "workflow", None, "g1").is_err());
    assert!(reentry(&tx, &request, "owner").is_ok());
    tx.connection()
        .execute_batch("DROP TRIGGER fail_claim")
        .unwrap();
    adopt_recovery(&tx, &record, &snap, "owner", "workflow", None, "g1").unwrap();
    let mut next = snap.clone();
    next.executions[0].status = ExecutionStatus::Failed;
    assert!(
        settle_adopted(
            &tx,
            &record,
            "owner",
            &snap,
            &next,
            &GitDisposition::NoEffect,
            "stale"
        )
        .is_err()
    );
    assert!(
        settle_adopted(
            &tx,
            &record,
            "owner",
            &snap,
            &next,
            &GitDisposition::Ambiguous,
            "g1"
        )
        .is_err()
    );
    tx.connection().execute_batch("CREATE TRIGGER fail_proof BEFORE UPDATE ON workflow_attempt_proofs BEGIN SELECT RAISE(ABORT, 'injected'); END;").unwrap();
    assert!(
        settle_adopted(
            &tx,
            &record,
            "owner",
            &snap,
            &next,
            &GitDisposition::NoEffect,
            "g1"
        )
        .is_err()
    );
    tx.connection()
        .execute_batch("DROP TRIGGER fail_proof")
        .unwrap();
    settle_adopted(
        &tx,
        &record,
        "owner",
        &snap,
        &next,
        &GitDisposition::NoEffect,
        "g1",
    )
    .unwrap();
    assert!(
        settle_adopted(
            &tx,
            &record,
            "owner",
            &snap,
            &next,
            &GitDisposition::NoEffect,
            "g1"
        )
        .is_err()
    );
}
#[test]
fn rejects_legacy_import_claim_and_nonrunning() {
    let mut db = crate::test_db::TestDb::open_in_memory().unwrap();
    schemas(&db);
    let (mut snap, r) = fixture();
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    snap.executions[0].status = ExecutionStatus::Failed;
    let mut next = snap.executions[0].clone();
    next.execution_id = ExecutionId::new("next").unwrap();
    next.status = ExecutionStatus::Running;
    snap.executions.push(next);
    session::create_owned(&tx, &snap, "owner", "workflow").unwrap();
    let mut next_r = r.clone();
    next_r.execution_id = ExecutionId::new("next").unwrap();
    assert!(matches!(
        stage(&tx, &next_r, "owner"),
        Err(Error::Unresolved)
    ));
    assert!(stage(&tx, &r, "owner").is_err());
    tx.connection()
        .execute(
            "INSERT INTO workflow_claim_protocol VALUES (?1,1)",
            params![r.session_id.as_str()],
        )
        .unwrap();
    assert!(matches!(
        stage(&tx, &next_r, "owner"),
        Err(Error::Unsupported)
    ));
}
#[test]
fn injected_settlement_failure_rolls_back_record_and_proof() {
    let mut db = crate::test_db::TestDb::open_in_memory().unwrap();
    schemas(&db);
    let (snap, r) = fixture();
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    session::create_owned(&tx, &snap, "owner", "workflow").unwrap();
    let record = stage(&tx, &r, "owner").unwrap();
    tx.connection().execute_batch("CREATE TRIGGER fail_proof BEFORE UPDATE ON workflow_attempt_proofs BEGIN SELECT RAISE(ABORT, 'injected'); END;").unwrap();
    assert!(
        settle(
            &tx,
            &record,
            "owner",
            &snap,
            &snap,
            &GitDisposition::NoEffect
        )
        .is_err()
    );
    assert_eq!(reentry(&tx, &r, "owner").unwrap(), record);
    let state: String = tx
        .connection()
        .query_row("SELECT state FROM workflow_git_attempts", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(state, "staged");
}
#[test]
fn retries_require_matching_capability_and_database_predecessor() {
    let mut db = crate::test_db::TestDb::open_in_memory().unwrap();
    schemas(&db);
    let (snap, r) = fixture();
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    session::create_owned(&tx, &snap, "owner", "workflow").unwrap();
    let record = stage(&tx, &r, "owner").unwrap();
    let mut stopped = snap.clone();
    stopped.executions[0].status = ExecutionStatus::Failed;
    settle(
        &tx,
        &record,
        "owner",
        &snap,
        &stopped,
        &GitDisposition::StoppedUnknown,
    )
    .unwrap();
    let mut retry = stopped.clone();
    let mut execution = retry.executions[0].clone();
    execution.execution_id = ExecutionId::new("retry").unwrap();
    execution.status = ExecutionStatus::Running;
    retry.executions.push(execution);
    session::save_with_cancellation_settlement(&tx, &retry, false).unwrap();
    let mut request = r.clone();
    request.execution_id = ExecutionId::new("retry").unwrap();
    request.capability_digest = "b".repeat(64);
    assert!(matches!(
        stage(&tx, &request, "owner"),
        Err(Error::CapabilityDrift)
    ));
    request.capability_digest = r.capability_digest.clone();
    let next = stage(&tx, &request, "owner").unwrap();
    assert_eq!(next.ordinal, 2);
    assert_eq!(next.predecessors, vec![r.execution_id]);
}
#[test]
fn receipt_is_private_owner_bound_and_duplicate_effect_rolls_back() {
    let mut db = crate::test_db::TestDb::open_in_memory().unwrap();
    schemas(&db);
    let (snap, r) = fixture();
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    session::create_owned(&tx, &snap, "owner", "workflow").unwrap();
    let record = stage(&tx, &r, "owner").unwrap();
    let receipt = GitFinalizationReceipt {
        route: r.route,
        journal_key: "journal".into(),
        journal_digest: "c".repeat(64),
        operation_token: "private".into(),
        candidate: "candidate".into(),
        branch: "branch".into(),
        remote_ref: None,
        already_committed: false,
        binding_execution_id: Some(r.execution_id.clone()),
    };
    let mut staged = snap.clone();
    staged.executions[0].accepted_output = Some(serde_json::json!({"ok":true}));
    staged.executions[0].set_pending_route_publication(serde_json::json!({"ready":true}));
    settle(
        &tx,
        &record,
        "owner",
        &snap,
        &staged,
        &GitDisposition::Committed {
            receipt: receipt.clone(),
        },
    )
    .unwrap();
    assert_eq!(
        receipts(&tx, &r.session_id, "owner").unwrap(),
        vec![receipt.clone()]
    );
    assert!(receipts(&tx, &r.session_id, "foreign").is_err());
    assert!(!serde_json::to_string(&staged).unwrap().contains("private"));
    let mut next = staged.clone();
    next.executions[0].status = ExecutionStatus::Completed;
    session::save_with_cancellation_settlement(&tx, &next, false).unwrap();
    let mut execution = next.executions[0].clone();
    execution.execution_id = ExecutionId::new("next").unwrap();
    execution.status = ExecutionStatus::Running;
    execution.accepted_output = None;
    execution.metadata = serde_json::json!({});
    next.executions.push(execution);
    session::save_with_cancellation_settlement(&tx, &next, false).unwrap();
    let mut new_request = r.clone();
    new_request.execution_id = ExecutionId::new("next").unwrap();
    let next_record = stage(&tx, &new_request, "owner").unwrap();
    let mut next_staged = next.clone();
    next_staged.executions[1].accepted_output = Some(serde_json::json!({}));
    next_staged.executions[1].set_pending_route_publication(serde_json::json!({}));
    assert!(
        settle(
            &tx,
            &next_record,
            "owner",
            &next,
            &next_staged,
            &GitDisposition::Committed { receipt }
        )
        .is_err()
    );
    assert_eq!(reentry(&tx, &new_request, "owner").unwrap(), next_record);
}
#[test]
fn imported_and_ambiguous_attempts_stay_closed() {
    let mut db = crate::test_db::TestDb::open_in_memory().unwrap();
    schemas(&db);
    let (mut snap, r) = fixture();
    snap.executions[0].set_imported_from(serde_json::json!({"forged": true}));
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    session::create_owned(&tx, &snap, "owner", "workflow").unwrap();
    assert!(stage(&tx, &r, "owner").is_err());
    snap.executions[0].metadata = serde_json::json!({});
    session::save_with_cancellation_settlement(&tx, &snap, false).unwrap();
    let record = stage(&tx, &r, "owner").unwrap();
    let mut stopped = snap.clone();
    stopped.executions[0].status = ExecutionStatus::Failed;
    settle(
        &tx,
        &record,
        "owner",
        &snap,
        &stopped,
        &GitDisposition::Ambiguous,
    )
    .unwrap();
    let mut retry = stopped.clone();
    let mut e = retry.executions[0].clone();
    e.execution_id = ExecutionId::new("retry").unwrap();
    e.status = ExecutionStatus::Running;
    retry.executions.push(e);
    session::save_with_cancellation_settlement(&tx, &retry, false).unwrap();
    let mut next = r.clone();
    next.execution_id = ExecutionId::new("retry").unwrap();
    assert!(matches!(stage(&tx, &next, "owner"), Err(Error::Ambiguous)));
}
#[test]
fn replay_rejects_foreign_journal_and_mismatched_receipt() {
    let mut db = crate::test_db::TestDb::open_in_memory().unwrap();
    schemas(&db);
    let (snap, r) = fixture();
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    session::create_owned(&tx, &snap, "owner", "workflow").unwrap();
    let first = stage(&tx, &r, "owner").unwrap();
    let mut stopped = snap.clone();
    stopped.executions[0].status = ExecutionStatus::Failed;
    settle(
        &tx,
        &first,
        "owner",
        &snap,
        &stopped,
        &GitDisposition::StoppedUnknown,
    )
    .unwrap();
    let mut retry = stopped.clone();
    let mut e = retry.executions[0].clone();
    e.execution_id = ExecutionId::new("retry").unwrap();
    e.status = ExecutionStatus::Running;
    retry.executions.push(e);
    session::save_with_cancellation_settlement(&tx, &retry, false).unwrap();
    let mut request = r.clone();
    request.execution_id = ExecutionId::new("retry").unwrap();
    let record = stage(&tx, &request, "owner").unwrap();
    let receipt = GitFinalizationReceipt {
        route: r.route,
        journal_key: "shared".into(),
        journal_digest: "c".repeat(64),
        operation_token: "private".into(),
        candidate: "candidate".into(),
        branch: "branch".into(),
        remote_ref: None,
        already_committed: true,
        binding_execution_id: Some(r.execution_id.clone()),
    };
    let mut output = retry.clone();
    output.executions[1].accepted_output = Some(serde_json::json!({}));
    output.executions[1].set_pending_route_publication(serde_json::json!({}));
    tx.connection().execute("INSERT INTO workflow_git_attempts VALUES (?1,'foreign','owner','workflow','other','node','commit','foreign-chain',1,NULL,?2,'committed',?3,?4,'shared')",params![r.session_id.as_str(),r.capability_digest,serde_json::to_vec(&receipt).unwrap(),"digest"]).unwrap();
    let replay = GitDisposition::Replayed {
        receipt: receipt.clone(),
        from: r.execution_id.clone(),
    };
    assert!(settle(&tx, &record, "owner", &retry, &output, &replay).is_err());
    tx.connection()
        .execute(
            "DELETE FROM workflow_git_attempts WHERE execution_id='foreign'",
            [],
        )
        .unwrap();
    let mut original = receipt.clone();
    original.journal_digest = "d".repeat(64);
    tx.connection().execute("INSERT INTO workflow_git_attempts VALUES (?1,'prior','owner','workflow','step','node','commit',?2,3,NULL,?3,'committed',?4,?5,'other-journal')",params![r.session_id.as_str(),record.chain_id,r.capability_digest,serde_json::to_vec(&original).unwrap(),"digest"]).unwrap();
    assert!(settle(&tx, &record, "owner", &retry, &output, &replay).is_err());
    assert_eq!(reentry(&tx, &request, "owner").unwrap(), record);
}
#[test]
fn snapshot_write_failure_and_public_token_leave_attempt_staged() {
    let mut db = crate::test_db::TestDb::open_in_memory().unwrap();
    schemas(&db);
    let (snap, r) = fixture();
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    session::create_owned(&tx, &snap, "owner", "workflow").unwrap();
    let record = stage(&tx, &r, "owner").unwrap();
    let receipt = GitFinalizationReceipt {
        route: r.route,
        journal_key: "key".into(),
        journal_digest: "c".repeat(64),
        operation_token: "private-token".into(),
        candidate: "candidate".into(),
        branch: "branch".into(),
        remote_ref: None,
        already_committed: false,
        binding_execution_id: Some(r.execution_id.clone()),
    };
    let disposition = GitDisposition::Committed { receipt };
    let mut next = snap.clone();
    next.executions[0].accepted_output = Some(serde_json::json!({"nested":["private-token"]}));
    next.executions[0].set_pending_route_publication(serde_json::json!({}));
    assert!(settle(&tx, &record, "owner", &snap, &next, &disposition).is_err());
    next.executions[0].accepted_output = Some(serde_json::json!({"ok":true}));
    tx.connection().execute_batch("CREATE TRIGGER fail_snapshot BEFORE UPDATE ON workflow_runtime_snapshots BEGIN SELECT RAISE(ABORT, 'injected'); END;").unwrap();
    assert!(settle(&tx, &record, "owner", &snap, &next, &disposition).is_err());
    assert_eq!(reentry(&tx, &r, "owner").unwrap(), record);
    assert_eq!(
        session::load_owned(&tx, &r.session_id, "owner")
            .unwrap()
            .unwrap()
            .1,
        snap
    );
}
#[test]
fn rerun_destination_rejected() {
    let mut db = crate::test_db::TestDb::open_in_memory().unwrap();
    schemas(&db);
    let (mut snap, r) = fixture();
    snap.recovery_lineage = Some(
        serde_json::from_value(
            serde_json::json!({"entryMode":"resume", "inputReusePolicy":"none"}),
        )
        .unwrap(),
    );
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    session::create_owned(&tx, &snap, "owner", "workflow").unwrap();
    assert!(stage(&tx, &r, "owner").is_err());
}

#[path = "git_predecessor_tests.rs"]
mod predecessor;
