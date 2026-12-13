#![cfg(unix)]
use chrono::{TimeDelta, Utc};
use noko_session::model::{SessionId, SessionSnapshot, SessionStatus};
use noko_sqlitex::turso::{TransactionBehavior::Immediate, params};
use noko_store_sqlite::{Tx, session};
use noko_work::{
    enums::TaskState,
    ids::{AttemptId, DecisionId, IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    placement::resolver::{Host, Requirement},
    task::Task,
    workstore::{
        schema,
        start::{self, StartInput},
    },
};
use noko_workflow::model::WorkflowId;
use serde_json::json;

#[test]
fn start_claim_is_exact_atomic_and_survives_reopen() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    schema::initialize(&Tx::new(&txn), &root.join("runtime-message-log.sqlite")).unwrap();
    txn.execute("INSERT INTO work_intents VALUES('intent','{}')", [])
        .unwrap();
    let task_id = TaskId::new("task").unwrap();
    let attempt_id = AttemptId::new("attempt").unwrap();
    let decision_id = DecisionId::new("decision").unwrap();
    let mut task = Task::new(
        task_id.clone(),
        IntentId::new("intent").unwrap(),
        "title".into(),
        "instruction".into(),
    );
    task.state = TaskState::Ready;
    task.plan = Some(TaskPlan::Workflow {
        workflow: WorkflowReference {
            name: "workflow".into(),
            scope: None,
            workflow_definition_dir: None,
        },
    });
    txn.execute(
        "INSERT INTO work_tasks VALUES('task','intent',1,0,'ready',?1)",
        params![serde_json::to_string(&task).unwrap()],
    )
    .unwrap();
    let id = SessionId::new("session").unwrap();
    let now = Utc::now();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let host = Host {
        host_id: "host".into(),
        observed_at_ms: now.timestamp_millis(),
        capacity: Some(1),
        traits: Default::default(),
        plugins: Default::default(),
        backends: Default::default(),
    };
    let requirements = [Requirement {
        id: "workflow".into(),
        required_traits: Default::default(),
        plugin: None,
        backend: None,
    }];
    let workflow_evidence = json!({"workflow":{"id":"workflow"},"payloads":{}});
    let input = || StartInput {
        task_id: &task_id,
        expected_version: 1,
        attempt_id: &attempt_id,
        decision_id: &decision_id,
        snapshot: &snapshot,
        workflow_evidence: &workflow_evidence,
        owner: "owner",
        local_host: &host,
        workers: &[],
        requirements: &requirements,
        placement_maximum_age_ms: 300_000,
        claim_generation: "claim-generation",
        launch_token: &[1; 32],
        lease_credential: &[2; 32],
        now,
    };
    txn.execute("INSERT INTO work_pending_reservations(id,task_id,consumed,payload_json) VALUES('pending','task',0,json_object('kind','takeover'))", []).unwrap();
    assert!(start::reserve_and_admit(&Tx::new(&txn), input()).is_err());
    assert_eq!(
        txn.query_row(
            "SELECT consumed FROM work_pending_reservations WHERE id='pending'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );
    txn.execute(
        "DELETE FROM work_pending_reservations WHERE id='pending'",
        [],
    )
    .unwrap();
    // An admission failure rolls back the entire Work transition even if the caller commits.
    session::create_new(&Tx::new(&txn), &snapshot).unwrap();
    assert!(start::reserve_and_admit(&Tx::new(&txn), input()).is_err());
    let count: i64 = txn
        .query_row("SELECT count(*) FROM work_attempts", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 0);
    txn.execute(
        "DELETE FROM workflow_runtime_snapshots WHERE session_id=?1",
        params![id.as_str()],
    )
    .unwrap();
    let attempt = start::reserve_and_admit(&Tx::new(&txn), input()).unwrap();
    assert_eq!(attempt.session_id, id.as_str());
    assert!(start::reserve_and_admit(&Tx::new(&txn), input()).is_err());
    let (phase, owner, generation): (String, String, String) = txn
        .query_row(
            "SELECT phase,owner,generation FROM workflow_session_claims WHERE session_id=?1",
            params![id.as_str()],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert_eq!(
        (phase.as_str(), owner.as_str(), generation.as_str()),
        ("reserved", "owner", "claim-generation")
    );
    let admission: Vec<u8> = txn
        .query_row(
            "SELECT admission_json FROM workflow_execution_admissions WHERE session_id=?1",
            params![id.as_str()],
            |r| r.get(0),
        )
        .unwrap();
    let value: serde_json::Value = serde_json::from_slice(&admission).unwrap();
    assert_eq!(
        value,
        json!({"kind":"workStart","taskId":"task","attemptId":"attempt","fence":1,"hostId":"host","sessionId":"session","workflowId":"workflow","workflowEvidence":{"workflow":{"id":"workflow"},"payloads":{}},"attemptGeneration":1,"claimGeneration":"claim-generation","leaseCredentialDigest":noko_work::workstore::lease::credential_digest(&[2;32])})
    );
    let digest: String = txn
        .query_row(
            "SELECT credential_digest FROM work_leases WHERE session_id=?1",
            params![id.as_str()],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(
        digest,
        noko_work::workstore::lease::credential_digest(&[2; 32])
    );
    txn.commit().unwrap();
    drop(db);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let count: i64 = db
        .connection()
        .query_row(
            "SELECT count(*) FROM workflow_session_claims WHERE session_id=?1 AND phase='reserved'",
            params![id.as_str()],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
    assert_eq!(
        db.connection()
            .query_row(
                "SELECT count(*) FROM work_attempts WHERE launch_phase='reserved'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
        0
    );
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    assert!(noko_work::workstore::orphan::fence_orphan(&Tx::new(&txn), id.as_str(), now).is_err());
    assert_eq!(
        noko_work::workstore::orphan::fence_orphan(
            &Tx::new(&txn),
            id.as_str(),
            now + TimeDelta::minutes(6)
        )
        .unwrap(),
        2
    );
    let phase: String = txn
        .query_row(
            "SELECT phase FROM workflow_session_claims WHERE session_id=?1",
            params![id.as_str()],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(phase, "released");
    txn.commit().unwrap();
}

#[test]
fn full_rerun_requires_current_authority_and_budget() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    schema::initialize(&Tx::new(&txn), &root.join("runtime-message-log.sqlite")).unwrap();
    txn.execute("INSERT INTO work_intents VALUES('intent','{}')", [])
        .unwrap();
    let task_id = TaskId::new("task").unwrap();
    let attempt_id = AttemptId::new("attempt").unwrap();
    let decision_id = DecisionId::new("decision").unwrap();
    let mut task = Task::new(
        task_id.clone(),
        IntentId::new("intent").unwrap(),
        "title".into(),
        "instruction".into(),
    );
    task.state = TaskState::Ready;
    task.plan = Some(TaskPlan::Workflow {
        workflow: WorkflowReference {
            name: "workflow".into(),
            scope: None,
            workflow_definition_dir: None,
        },
    });
    txn.execute(
        "INSERT INTO work_tasks VALUES('task','intent',1,0,'ready',?1)",
        params![serde_json::to_string(&task).unwrap()],
    )
    .unwrap();
    let id = SessionId::new("session").unwrap();
    let now = Utc::now();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let host = Host {
        host_id: "host".into(),
        observed_at_ms: now.timestamp_millis(),
        capacity: Some(1),
        traits: Default::default(),
        plugins: Default::default(),
        backends: Default::default(),
    };
    let requirements = [Requirement {
        id: "workflow".into(),
        required_traits: Default::default(),
        plugin: None,
        backend: None,
    }];
    let workflow_evidence = json!({"workflow":{"id":"workflow"},"payloads":{}});
    let input = || StartInput {
        task_id: &task_id,
        expected_version: 1,
        attempt_id: &attempt_id,
        decision_id: &decision_id,
        snapshot: &snapshot,
        workflow_evidence: &workflow_evidence,
        owner: "owner",
        local_host: &host,
        workers: &[],
        requirements: &requirements,
        placement_maximum_age_ms: 300_000,
        claim_generation: "claim-generation",
        launch_token: &[1; 32],
        lease_credential: &[2; 32],
        now,
    };
    let mut first = start::reserve_and_admit(&Tx::new(&txn), input()).unwrap();
    first.state = noko_work::enums::AttemptState::Reconciled;
    first.superseded_by_fence = Some(2);
    txn.execute("UPDATE work_attempts SET state='reconciled',superseded_by_fence=2,payload_json=?1 WHERE attempt_id='attempt'", params![serde_json::to_string(&first).unwrap()]).unwrap();
    txn.execute(
        "UPDATE work_leases SET state='released' WHERE session_id='session'",
        [],
    )
    .unwrap();
    task.state = TaskState::NeedsDecision;
    task.version = 3;
    task.fence = 2;
    txn.execute(
        "UPDATE work_tasks SET state='needsDecision',version=3,fence=2,payload_json=?1 WHERE id='task'",
        params![serde_json::to_string(&task).unwrap()],
    )
    .unwrap();
    let repeat_decision = DecisionId::new("repeat-decision").unwrap();
    let decision = noko_work::records::Decision {
        id: repeat_decision.clone(),
        task_id: task_id.clone(),
        attempt_id: Some(attempt_id.clone()),
        producer: noko_work::records::DecisionProducer::Human,
        kind: noko_work::records::DecisionKind::Rerun { from_step_id: None },
        reason: "retry".into(),
        caused_by: vec![],
        created_at: now,
    };
    txn.execute("INSERT INTO work_pending_reservations(id,task_id,consumed,payload_json) VALUES('pending','task',0,json_object('kind','takeover'))", []).unwrap();
    assert!(start::apply_human_full_rerun(&Tx::new(&txn), 3, &decision).is_err());
    assert_eq!(
        txn.query_row(
            "SELECT consumed FROM work_pending_reservations WHERE id='pending'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );
    txn.execute(
        "DELETE FROM work_pending_reservations WHERE id='pending'",
        [],
    )
    .unwrap();
    assert!(start::apply_human_full_rerun(&Tx::new(&txn), 2, &decision).is_err());
    start::apply_human_full_rerun(&Tx::new(&txn), 3, &decision).unwrap();
    task.state = TaskState::Scheduled;
    task.version = 4;
    let next_attempt = AttemptId::new("next-attempt").unwrap();
    let mut next = snapshot.clone();
    next.session_id = SessionId::new("next-session").unwrap();
    next.root_session_id = next.session_id.clone();
    let repeat = |version| StartInput {
        task_id: &task_id,
        expected_version: version,
        attempt_id: &next_attempt,
        decision_id: &repeat_decision,
        snapshot: &next,
        workflow_evidence: &workflow_evidence,
        owner: "owner",
        local_host: &host,
        workers: &[],
        requirements: &requirements,
        placement_maximum_age_ms: 300_000,
        claim_generation: "next-claim",
        launch_token: &[3; 32],
        lease_credential: &[4; 32],
        now,
    };
    assert!(start::reserve_and_admit(&Tx::new(&txn), repeat(3)).is_err());
    task.guard.budget = Some(noko_work::task::BudgetGuard {
        max_attempts: Some(1),
        ..Default::default()
    });
    txn.execute(
        "UPDATE work_tasks SET payload_json=?1 WHERE id='task'",
        params![serde_json::to_string(&task).unwrap()],
    )
    .unwrap();
    assert!(start::reserve_and_admit(&Tx::new(&txn), repeat(3)).is_err());
    task.guard.budget = None;
    txn.execute(
        "UPDATE work_tasks SET payload_json=?1 WHERE id='task'",
        params![serde_json::to_string(&task).unwrap()],
    )
    .unwrap();
    session::create_new(&Tx::new(&txn), &next).unwrap();
    assert!(start::reserve_and_admit(&Tx::new(&txn), repeat(4)).is_err());
    let count: i64 = txn
        .query_row("SELECT count(*) FROM work_attempts", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 1);
    txn.execute(
        "DELETE FROM workflow_runtime_snapshots WHERE session_id='next-session'",
        [],
    )
    .unwrap();
    let attempt = start::reserve_and_admit(&Tx::new(&txn), repeat(4)).unwrap();
    assert_eq!(attempt.generation, 2);
    assert_eq!(
        attempt.entry,
        noko_work::attempt::AttemptEntry::RerunFromStep { step_id: None }
    );
    assert!(start::reserve_and_admit(&Tx::new(&txn), repeat(4)).is_err());
}
