#![cfg(unix)]

use chrono::{DateTime, TimeDelta, Utc};
use noko_session::model::{SessionId, SessionSnapshot, SessionStatus};
use noko_sqlitex::turso::{TransactionBehavior::Immediate, params};
use noko_store_sqlite::{Tx, session};
use noko_work::{
    attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
    enums::{AttemptState, LaunchPhase, TaskState},
    handover::{
        answer_schema::ValidatorOptions,
        model::{HandoverContract, HandoverPacket},
    },
    ids::{AttemptId, DecisionId, HandoverId, IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    records::{Decision, DecisionKind, DecisionProducer},
    task::Task,
    workstore::{TransitionError, handover, launch, lease, report, schema, takeover},
};
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
use std::{
    path::Path,
    sync::{Arc, Barrier},
};

const SOURCE_SECRET: &[u8] = b"synthetic-original-credential-32bytes";
const SUCCESSOR_SECRET: &[u8] = b"synthetic-successor-credential-32bytes";
const PREDECESSOR: &str = "source-attempt";
const SOURCE_SESSION: &str = "source-session";

fn now() -> DateTime<Utc> {
    "2026-12-01T04:00:00Z".parse().unwrap()
}

fn fixture(root: &Path) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut db = noko_store_sqlite::schema::open(root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    schema::initialize(&Tx::new(&txn), &root.join("runtime-message-log.sqlite")).unwrap();
    txn.execute("INSERT INTO work_intents VALUES('intent','{}')", [])
        .unwrap();
    let mut task = Task::new(
        TaskId::new("task").unwrap(),
        IntentId::new("intent").unwrap(),
        "synthetic".into(),
        "synthetic".into(),
    );
    task.state = TaskState::Running;
    task.fence = 5;
    task.plan = Some(TaskPlan::Workflow {
        workflow: WorkflowReference {
            name: "workflow".into(),
            scope: None,
            workflow_definition_dir: None,
        },
    });
    txn.execute(
        "INSERT INTO work_tasks VALUES('task','intent',1,5,'running',?1)",
        params![serde_json::to_string(&task).unwrap()],
    )
    .unwrap();
    let attempt = Attempt {
        id: AttemptId::new(PREDECESSOR).unwrap(),
        task_id: task.id,
        generation: 4,
        session_id: SOURCE_SESSION.into(),
        entry: AttemptEntry::Start,
        lineage: None,
        isolation: None,
        state: AttemptState::Prepared,
        outcome: None,
        launch: Some(AttemptLaunchMetadata {
            phase: LaunchPhase::Authorized,
            token_digest: String::new(),
            reserved_at: now(),
            authorized_at: Some(now()),
            node_started_at: None,
            updated_at: now(),
        }),
        judged_attempt_id: None,
        takeover_lineage: None,
        superseded_by_fence: None,
    };
    txn.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,payload_json) VALUES(?1,?2,'task','prepared',4,'authorized',?3)", params![SOURCE_SESSION,PREDECESSOR,serde_json::to_string(&attempt).unwrap()]).unwrap();
    txn.execute(
        "INSERT INTO work_leases VALUES(?1,5,'active',?2,?3)",
        params![
            SOURCE_SESSION,
            lease::credential_digest(SOURCE_SECRET),
            (now() + TimeDelta::minutes(1)).to_rfc3339()
        ],
    )
    .unwrap();
    txn.commit().unwrap();
}

fn snapshot(session: &str, status: SessionStatus) -> SessionSnapshot {
    let id = SessionId::new(session).unwrap();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status,
        failure_kind: None,
        current_step_id: None,
        created_at: now(),
        updated_at: now() + TimeDelta::seconds(1),
        executions: Vec::new(),
        messages: Vec::new(),
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}

fn admit_continuation(root: &Path, running: &SessionSnapshot) {
    let store = noko_store_sqlite::session::SqliteStore::from_database(
        noko_store_sqlite::schema::open(root).unwrap(),
    );
    let admission = json!({"kind":"workStart", "taskId":"task", "attemptId":PREDECESSOR,
        "sessionId":SOURCE_SESSION, "workflowEvidence":{"workflow":{"id":"workflow",
        "nodes":[{"id":"next","kind":"agent"}]}}});
    store
        .create_owned_snapshot_with_admission(running, "owner", "workflow", &admission)
        .unwrap();
}

fn packet(reason: Value) -> HandoverPacket {
    let mut packet = HandoverPacket::new(HandoverContract {
        guard_policy: json!({}),
        properties: serde_json::from_value(json!({"resumeStepId":"next"})).unwrap(),
    });
    packet.properties = serde_json::from_value(json!({
        "id":"handover","taskId":"task","intentId":"intent","fromAttemptId":PREDECESSOR,
        "fromSessionId":SOURCE_SESSION,"generation":4,"createdAt":"2026-12-01T04:00:01.000Z",
        "reason":reason,"workflow":{"workflowId":"workflow"}
    }))
    .unwrap();
    packet.sealed().unwrap()
}

fn source_report<'a>(
    id: &'a AttemptId,
    snap: &'a SessionSnapshot,
    packet: Option<&'a HandoverPacket>,
) -> report::ReportInput<'a> {
    report::ReportInput {
        attempt_id: id,
        fence: 5,
        lease_credential: SOURCE_SECRET,
        snapshot: snap,
        deliverables: &[],
        handover: packet,
        now: now() + TimeDelta::seconds(2),
    }
}

fn reserve(
    tx: &Tx<'_>,
    session_id: &str,
    traits: &[String],
) -> Result<takeover::TakeoverReservation, TransitionError> {
    takeover::reserve(
        tx,
        takeover::TakeoverInput {
            task_id: &TaskId::new("task").unwrap(),
            handover_id: &HandoverId::new("handover").unwrap(),
            attempt_id: &AttemptId::new(format!("{session_id}-attempt")).unwrap(),
            session_id,
            decision_id: &DecisionId::new(format!("{session_id}-decision")).unwrap(),
            host_id: "fixture-host",
            traits,
            backend: None,
            model: None,
            lease_credential: SUCCESSOR_SECRET,
            now: now() + TimeDelta::seconds(3),
        },
    )
}

#[test]
fn sealed_handover_has_one_concurrent_successor_and_reports_replay_once() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    let packet = packet(json!({"kind":"userPresenceRequired","presence":{"traits":["screen"]}}));
    session::save(&tx, &snapshot(SOURCE_SESSION, SessionStatus::Running)).unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    let initial = report::reconcile(&tx, source_report(&id, &suspended, Some(&packet))).unwrap();
    assert_eq!(initial.task_state, TaskState::Waiting);
    assert_eq!(initial.handover_id.as_ref().unwrap().as_str(), "handover");
    assert_eq!(
        report::reconcile(&tx, source_report(&id, &suspended, None)).unwrap(),
        initial
    );
    assert!(matches!(
        reserve(&tx, "wrong-traits", &[]),
        Err(TransitionError::Conflict)
    ));
    txn.commit().unwrap();
    assert_eq!(handover::awaiting_handovers(&root).unwrap().len(), 1);

    let gate = Arc::new(Barrier::new(3));
    let contenders: Vec<_> = ["remote-one", "remote-two"]
        .into_iter()
        .map(|name| {
            let gate = gate.clone();
            let root = root.clone();
            std::thread::spawn(move || {
                let mut db = noko_store_sqlite::schema::open(&root).unwrap();
                gate.wait();
                let txn = db
                    .connection_mut()
                    .transaction_with_behavior(Immediate)
                    .unwrap();
                let result = reserve(&Tx::new(&txn), name, &["screen".into()]);
                txn.commit().unwrap();
                result
            })
        })
        .collect();
    gate.wait();
    let mut outcomes: Vec<_> = contenders
        .into_iter()
        .map(|thread| thread.join().unwrap())
        .collect();
    assert_eq!(
        outcomes
            .iter()
            .filter(|result| matches!(result, Err(TransitionError::Conflict)))
            .count(),
        1
    );
    let winner = outcomes.drain(..).find_map(Result::ok).unwrap();
    assert_eq!(winner.attempt.generation, 5);
    assert_eq!(winner.fence, 7);
    assert_eq!(
        winner
            .attempt
            .takeover_lineage
            .as_ref()
            .unwrap()
            .from_attempt_id,
        id
    );
    assert!(handover::awaiting_handovers(&root).unwrap().is_empty());

    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    launch::mark_node_started(
        &tx,
        &winner.attempt.session_id,
        now() + TimeDelta::seconds(4),
    )
    .unwrap();
    let completed = snapshot(&winner.attempt.session_id, SessionStatus::Completed);
    let report = |snap, credential, fence, instant| report::ReportInput {
        attempt_id: &winner.attempt.id,
        fence,
        lease_credential: credential,
        snapshot: snap,
        deliverables: &[],
        handover: None,
        now: instant,
    };
    let instant = now() + TimeDelta::seconds(5);
    assert_eq!(report::lease_fence(&tx, &winner.attempt.id).unwrap(), 7);
    assert!(matches!(
        report::reconcile(&tx, report(&completed, SOURCE_SECRET, 7, instant)),
        Err(TransitionError::Unauthorized)
    ));
    assert!(matches!(
        report::reconcile(&tx, report(&completed, SUCCESSOR_SECRET, 6, instant)),
        Err(TransitionError::Unauthorized)
    ));
    assert!(matches!(
        report::reconcile(
            &tx,
            report(&completed, SUCCESSOR_SECRET, 7, winner.expires_at)
        ),
        Err(TransitionError::Unauthorized)
    ));
    let invalid_session = snapshot("other-session", SessionStatus::Completed);
    assert!(matches!(
        report::reconcile(&tx, report(&invalid_session, SUCCESSOR_SECRET, 7, instant)),
        Err(TransitionError::InvalidInput)
    ));
    assert!(session::load(&tx, &completed.session_id).is_err());

    let result = report::reconcile(&tx, report(&completed, SUCCESSOR_SECRET, 7, instant)).unwrap();
    assert_eq!(result.task_state, TaskState::Succeeded);
    assert_eq!(result.decision_kind.as_deref(), Some("accept"));
    assert_eq!(
        session::load(&tx, &completed.session_id).unwrap(),
        completed
    );
    assert!(
        !lease::heartbeat(
            &tx,
            &winner.attempt.session_id,
            7,
            instant,
            instant + TimeDelta::minutes(1)
        )
        .unwrap()
    );
    txn.commit().unwrap();
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    assert_eq!(
        report::reconcile(&tx, report(&completed, SUCCESSOR_SECRET, 7, instant)).unwrap(),
        result
    );
    assert_eq!(report::lease_fence(&tx, &winner.attempt.id).unwrap(), 7);
    assert!(matches!(
        report::reconcile(
            &tx,
            report(&completed, SUCCESSOR_SECRET, 7, winner.expires_at)
        ),
        Err(TransitionError::Unauthorized)
    ));
    let changed = snapshot(&winner.attempt.session_id, SessionStatus::Failed);
    assert!(matches!(
        report::reconcile(&tx, report(&changed, SUCCESSOR_SECRET, 7, instant)),
        Err(TransitionError::Conflict)
    ));
    let count: i64 = txn.query_row("SELECT count(*) FROM work_evidence WHERE session_id=?1 AND id LIKE 'evidence-report-receipt-%'", params![&winner.attempt.session_id], |row|row.get(0)).unwrap();
    assert_eq!(count, 1);
    txn.commit().unwrap();
}

#[test]
fn questions_use_the_signed_packet_and_answers_are_consumed_with_reservation() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    let packet = packet(
        json!({"kind":"userInputRequired","question":{"id":"approval","answerSchema":{"type":"object","required":["ok"],"properties":{"ok":{"type":"boolean"}}}}}),
    );
    session::save(&tx, &snapshot(SOURCE_SESSION, SessionStatus::Running)).unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    report::reconcile(&tx, source_report(&id, &suspended, Some(&packet))).unwrap();
    assert!(reserve(&tx, "unanswered", &[]).is_err());
    let answer = Decision {
        id: DecisionId::new("answer").unwrap(),
        task_id: TaskId::new("task").unwrap(),
        attempt_id: Some(id.clone()),
        kind: DecisionKind::Answer {
            handover_id: HandoverId::new("handover").unwrap(),
            question_id: "approval".into(),
            answer: json!({"ok":true}),
        },
        producer: DecisionProducer::Human,
        reason: "synthetic".into(),
        caused_by: Vec::new(),
        created_at: now(),
    };
    handover::record_answer(
        &tx,
        &answer,
        handover::AnswerIds {
            evidence_id: "test-answer-evidence",
            reservation_id: "test-answer-reservation",
        },
        &ValidatorOptions::default(),
    )
    .unwrap();
    txn.execute_batch("CREATE TEMP TRIGGER reject_placement BEFORE INSERT ON work_evidence WHEN NEW.id LIKE 'evidence-placement-%' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END;").unwrap();
    assert!(reserve(&tx, "failed-answer-placement", &[]).is_err());
    assert_eq!(txn.query_row(
        "SELECT h.status,p.consumed FROM work_handovers h JOIN work_pending_reservations p ON p.task_id=h.task_id WHERE h.id='handover'",
        [], |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?)),
    ).unwrap(), ("sealed".into(), 0));
    txn.execute_batch("DROP TRIGGER reject_placement").unwrap();
    let result = reserve(&tx, "answered", &[]).unwrap();
    assert_eq!(result.answer, Some(answer));
    assert_eq!(
        txn.query_row(
            "SELECT consumed FROM work_pending_reservations WHERE id='test-answer-reservation'",
            [],
            |row| row.get::<_, i64>(0)
        )
        .unwrap(),
        1
    );
    txn.commit().unwrap();
}

#[test]
fn simultaneous_terminal_retry_respects_open_findings_and_keeps_one_receipt() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let admitted = Arc::new(Barrier::new(3));
    let gate = Arc::new(Barrier::new(3));
    let threads: Vec<_> = (0..2)
        .map(|_| {
            let admitted = admitted.clone();
            let gate = gate.clone();
            let root = root.clone();
            std::thread::spawn(move || {
                let mut db = noko_store_sqlite::schema::open(&root).unwrap();
                admitted.wait();
                gate.wait();
                let tx = db
                    .connection_mut()
                    .transaction_with_behavior(Immediate)
                    .unwrap();
                let attempt_id = AttemptId::new(PREDECESSOR).unwrap();
                let completed = snapshot(SOURCE_SESSION, SessionStatus::Completed);
                let result =
                    report::reconcile(&Tx::new(&tx), source_report(&attempt_id, &completed, None))
                        .unwrap();
                tx.commit().unwrap();
                result
            })
        })
        .collect();
    admitted.wait();
    let held = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    held.execute(
        "INSERT INTO work_findings VALUES('prior-finding','task',NULL,?1)",
        params![json!({"status":"open", "severity":"critical"}).to_string()],
    )
    .unwrap();
    gate.wait();
    held.commit().unwrap();
    let results: Vec<_> = threads
        .into_iter()
        .map(|thread| thread.join().unwrap())
        .collect();
    assert_eq!(results[0], results[1]);
    assert_eq!(results[0].task_state, TaskState::NeedsDecision);
    assert_eq!(results[0].decision_kind, None);
    assert_eq!(db.connection().query_row(
        "SELECT count(*) FROM work_evidence WHERE id='evidence-report-receipt-source-attempt'", [],
        |row| row.get::<_, i64>(0),
    ).unwrap(), 1);
}

#[test]
fn a_report_write_failure_and_a_bad_packet_leave_live_state_unchanged() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    let mut corrupt = packet(json!({"kind":"operatorMove"}));
    corrupt.properties.insert("generation".into(), json!(777));
    assert!(matches!(
        report::reconcile(&tx, source_report(&id, &suspended, Some(&corrupt))),
        Err(TransitionError::InvalidInput)
    ));
    txn.execute_batch("CREATE TEMP TRIGGER reject_report BEFORE INSERT ON work_decisions BEGIN SELECT RAISE(ABORT,'synthetic failure'); END;").unwrap();
    let completed = snapshot(SOURCE_SESSION, SessionStatus::Completed);
    assert!(report::reconcile(&tx, source_report(&id, &completed, None)).is_err());
    assert!(session::load(&tx, &completed.session_id).is_err());
    let row:(String,i64,String) = txn.query_row("SELECT t.state,t.fence,l.credential_digest FROM work_tasks t,work_leases l WHERE t.id='task' AND l.session_id=?1",params![SOURCE_SESSION], |r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).unwrap();
    assert_eq!(
        row,
        ("running".into(), 5, lease::credential_digest(SOURCE_SECRET))
    );
    assert_eq!(
        txn.query_row("SELECT count(*) FROM work_evidence", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    txn.commit().unwrap();
}

fn repository_deliverable(state: Value) -> Value {
    json!({"kind":"repository","repository":{
        "root":"/synthetic/repo","remote":"origin","branch":"noko/task/synthetic",
        "baseRevision":"base","headCommit":"head","state":state,"dirtyPaths":[]
    }})
}

#[test]
fn malformed_nested_deliverables_cannot_consume_lease_or_write_evidence() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let completed = snapshot(SOURCE_SESSION, SessionStatus::Completed);
    for bad in [
        json!({"kind":"repository","repository":{"state":{"kind":"published"}}}),
        json!({"kind":"document","document":{"store":"memory","ids":"not an array","producedByStepIds":[]}}),
        json!({"kind":"artifactBundle","artifactBundle":{"files":[{"path":"x","sha256":"bad","bytes":1}],"location":{"kind":"store","locator":"fixture","digest":"0".repeat(64),"writtenAt":now()}}}),
        json!({"kind":"localOnly","localOnly":{"kind":"fixture","path":"fixture","bytes":-1}}),
    ] {
        let mut input = source_report(&id, &completed, None);
        input.deliverables = std::slice::from_ref(&bad);
        assert!(matches!(
            report::reconcile(&tx, input),
            Err(TransitionError::InvalidInput)
        ));
    }
    assert!(session::load(&tx, &completed.session_id).is_err());
    let lease: (String, String) = txn
        .query_row(
            "SELECT state,credential_digest FROM work_leases WHERE session_id=?1",
            params![SOURCE_SESSION],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(
        lease,
        ("active".into(), lease::credential_digest(SOURCE_SECRET))
    );
    let evidence: i64 = txn
        .query_row("SELECT count(*) FROM work_evidence", [], |r| r.get(0))
        .unwrap();
    assert_eq!(evidence, 0);
    let good = [
        repository_deliverable(json!({"kind":"published"})),
        json!({"kind":"document","document":{"store":"memory","ids":["record"],"producedByStepIds":["step"]}}),
        json!({"kind":"artifactBundle","artifactBundle":{"files":[{"path":"x","sha256":"1".repeat(64),"bytes":1}],"location":{"kind":"store","locator":"fixture","digest":"0".repeat(64),"writtenAt":now()}}}),
        json!({"kind":"localOnly","localOnly":{"kind":"fixture","path":"fixture","bytes":1}}),
    ];
    let mut input = source_report(&id, &completed, None);
    input.deliverables = &good;
    assert_eq!(
        report::reconcile(&tx, input).unwrap().task_state,
        TaskState::Succeeded
    );
    let stored: String = txn.query_row("SELECT payload_json FROM work_evidence WHERE id='evidence-publication-report-source-attempt'", [], |r|r.get(0)).unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(&stored).unwrap()["deliverables"],
        json!(good)
    );
    txn.commit().unwrap();
}

#[test]
fn checkpoint_failed_packet_stays_sealed_without_reservation_or_fence_change() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    let mut packet = packet(json!({"kind":"operatorMove"}));
    packet.properties.insert(
        "deliverables".into(),
        json!([repository_deliverable(
            json!({"kind":"checkpointFailed","reason":"unpublished fixture"})
        )]),
    );
    let packet = packet.sealed().unwrap();
    session::save(&tx, &snapshot(SOURCE_SESSION, SessionStatus::Running)).unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    report::reconcile(&tx, source_report(&id, &suspended, Some(&packet))).unwrap();
    assert!(matches!(
        reserve(&tx, "blocked", &[]),
        Err(TransitionError::Store(
            noko_work::error::WorkStoreError::CheckpointFailed
        ))
    ));
    txn.commit().unwrap();
    let conn = db.connection();
    assert_eq!(
        conn.query_row(
            "SELECT state,version,fence FROM work_tasks WHERE id='task'",
            [],
            |r| Ok((
                r.get::<_, String>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, i64>(2)?
            ))
        )
        .unwrap(),
        ("waiting".into(), 2, 6)
    );
    assert_eq!(
        conn.query_row("SELECT count(*) FROM work_attempts", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert_eq!(handover::awaiting_handovers(&root).unwrap().len(), 1);
}

fn update_policy(tx: &Tx<'_>, configure: impl FnOnce(&mut Task)) {
    let payload: String = tx
        .connection()
        .query_row(
            "SELECT payload_json FROM work_tasks WHERE id='task'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let mut task: Task = serde_json::from_str(&payload).unwrap();
    configure(&mut task);
    tx.connection()
        .execute(
            "UPDATE work_tasks SET payload_json=?1 WHERE id='task'",
            params![serde_json::to_string(&task).unwrap()],
        )
        .unwrap();
}

fn gate_execution(tokens: i64) -> noko_session::model::StepExecution {
    serde_json::from_value(json!({
        "executionId":"gate-execution","stepId":"gate-step","nodeId":"gate-node","attempt":1,
        "status":"completed","inputSnapshot":{},"acceptedOutput":{"loopGate":{"acceptance":{"met":true}}},
        "startedAt":now(),"completedAt":now(),"tokens":tokens,"cost":0,"durationMs":0,"metadata":{}
    })).unwrap()
}

#[test]
fn terminal_acceptance_requires_recorded_verification_and_gate_judgment() {
    use noko_work::{
        decide::completion::{GateDeclaration, VerificationRequirement},
        model::AcceptanceCriterion,
    };
    for (verification, durable_acceptance, expected) in [
        (Some("passed"), Some(true), TaskState::Succeeded),
        (None, Some(true), TaskState::NeedsDecision),
        (Some("failed"), Some(true), TaskState::NeedsDecision),
        (Some("passed"), Some(false), TaskState::NeedsDecision),
        (Some("passed"), None, TaskState::NeedsDecision),
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        fixture(&root);
        let mut db = noko_store_sqlite::schema::open(&root).unwrap();
        let txn = db
            .connection_mut()
            .transaction_with_behavior(Immediate)
            .unwrap();
        let tx = Tx::new(&txn);
        update_policy(&tx, |task| {
            task.completion.gates.push(GateDeclaration {
                id: "quality".into(),
                step_id: "gate-step".into(),
                required: true,
            });
            task.completion.verification.push(VerificationRequirement {
                name: "test".into(),
                command: None,
            });
            task.completion.acceptance.push(AcceptanceCriterion {
                id: "require-quality".into(),
                statement: "synthetic".into(),
                gate_ids: vec!["quality".into()],
            });
        });
        txn.execute("INSERT INTO work_evidence VALUES('recorded-gate','task',?1,?2)",params![SOURCE_SESSION, json!({"kind":"gate","payload":{"gateId":"quality","stepId":"gate-step","stepExecutionId":"gate-execution","decision":"accepted","blockingFindingCount":0}}).to_string()]).unwrap();
        if let Some(verification) = verification {
            txn.execute("INSERT INTO work_evidence VALUES('recorded-verification','task',?1,?2)",params![SOURCE_SESSION, json!({"kind":"verification","payloadRef":{"kind":"inline","inline":{"id":"test","outcome":verification}}}).to_string()]).unwrap();
        }
        let mut completed = snapshot(SOURCE_SESSION, SessionStatus::Completed);
        let mut execution = gate_execution(0);
        if let Some(acceptance) = durable_acceptance {
            execution.accepted_output = Some(json!({"loopGate":{"acceptance":{"met":acceptance}}}));
            let mut prior = completed.clone();
            prior.status = SessionStatus::Running;
            prior.executions.push(execution.clone());
            session::save(&tx, &prior).unwrap();
        }
        // In the missing-evidence case, a reported accepted output is still not authoritative.
        completed.executions.push(execution);
        let id = AttemptId::new(PREDECESSOR).unwrap();
        let result = report::reconcile(&tx, source_report(&id, &completed, None)).unwrap();
        assert_eq!(result.task_state, expected);
        assert_eq!(
            result.decision_kind.as_deref(),
            (expected == TaskState::Succeeded).then_some("accept")
        );
        txn.commit().unwrap();
    }
}

#[test]
fn terminal_budgets_distinguish_verified_limits_exceeded_and_unknown() {
    use noko_work::{enums::ViolationAction, task::BudgetGuard};
    for (tokens, expected, guard_kind) in [
        (2, TaskState::Succeeded, None),
        (5, TaskState::Failed, Some("guardViolation")),
        (
            -1,
            TaskState::NeedsDecision,
            Some("guardEvidenceUnavailable"),
        ),
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        fixture(&root);
        let mut db = noko_store_sqlite::schema::open(&root).unwrap();
        let txn = db
            .connection_mut()
            .transaction_with_behavior(Immediate)
            .unwrap();
        let tx = Tx::new(&txn);
        update_policy(&tx, |task| {
            task.guard.on_violation = ViolationAction::Warn;
            task.guard.budget = Some(BudgetGuard {
                max_total_tokens: Some(5),
                max_wall_clock_ms: Some(2_000),
                ..BudgetGuard::default()
            });
        });
        let mut completed = snapshot(SOURCE_SESSION, SessionStatus::Completed);
        completed.executions.push(gate_execution(tokens));
        let id = AttemptId::new(PREDECESSOR).unwrap();
        let result = report::reconcile(&tx, source_report(&id, &completed, None)).unwrap();
        assert_eq!(result.task_state, expected);
        if let Some(kind) = guard_kind {
            let (stored_kind, cause): (String, Option<String>) = txn.query_row(
                "SELECT json_extract(e.payload_json,'$.kind'), json_extract(d.payload_json,'$.caused_by[0]') FROM work_evidence e LEFT JOIN work_decisions d ON d.id='decision-report-source-attempt' WHERE e.id='evidence-report-guard-source-attempt-0'",
                [],|row|Ok((row.get(0)?,row.get(1)?)),
            ).unwrap();
            assert_eq!(stored_kind, kind);
            assert_eq!(
                cause.as_deref(),
                (expected == TaskState::Failed).then_some("evidence-report-guard-source-attempt-0")
            );
        }
        txn.commit().unwrap();
    }
}

#[test]
fn terminal_wall_clock_guard_reads_prior_attempt_snapshot() {
    use noko_work::task::BudgetGuard;
    for (prior_exists, expected, code) in [
        (true, TaskState::Failed, "wallClockBudget"),
        (false, TaskState::NeedsDecision, "wallClock"),
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        fixture(&root);
        let mut db = noko_store_sqlite::schema::open(&root).unwrap();
        let txn = db
            .connection_mut()
            .transaction_with_behavior(Immediate)
            .unwrap();
        let tx = Tx::new(&txn);
        let source = AttemptId::new(PREDECESSOR).unwrap();
        let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
        let handover = packet(json!({"kind":"operatorMove"}));
        session::save(&tx, &snapshot(SOURCE_SESSION, SessionStatus::Running)).unwrap();
        report::stage_suspension(&tx, &source_report(&source, &suspended, Some(&handover)))
            .unwrap();
        report::reconcile(&tx, source_report(&source, &suspended, Some(&handover))).unwrap();
        let successor = reserve(&tx, "budget-successor", &[]).unwrap();
        update_policy(&tx, |task| {
            task.guard.budget = Some(BudgetGuard {
                max_wall_clock_ms: Some(1_500),
                ..BudgetGuard::default()
            })
        });
        if !prior_exists {
            txn.execute(
                "DELETE FROM workflow_runtime_snapshots WHERE session_id=?1",
                params![SOURCE_SESSION],
            )
            .unwrap();
        }
        let completed = snapshot(&successor.attempt.session_id, SessionStatus::Completed);
        let result = report::reconcile(
            &tx,
            report::ReportInput {
                attempt_id: &successor.attempt.id,
                fence: successor.fence,
                lease_credential: SUCCESSOR_SECRET,
                snapshot: &completed,
                deliverables: &[],
                handover: None,
                now: now() + TimeDelta::seconds(4),
            },
        )
        .unwrap();
        assert_eq!(result.task_state, expected);
        let guard: String = txn.query_row(
            "SELECT coalesce(json_extract(payload_json,'$.violation'),json_extract(payload_json,'$.fact')) FROM work_evidence WHERE id='evidence-report-guard-budget-successor-attempt-0'",
            [],|row|row.get(0),
        ).unwrap();
        assert_eq!(guard, code);
        txn.commit().unwrap();
    }
}

#[test]
fn latest_durable_gate_execution_controls_terminal_acceptance() {
    use noko_work::{decide::completion::GateDeclaration, model::AcceptanceCriterion};
    for (old_decision, old_count, new_met, latest_gate, expected) in [
        ("accepted", 0, json!(false), None, TaskState::NeedsDecision),
        (
            "accepted",
            0,
            json!(false),
            Some("valid"),
            TaskState::NeedsDecision,
        ),
        ("accepted", 0, json!(true), None, TaskState::NeedsDecision),
        (
            "accepted",
            0,
            json!("true"),
            Some("valid"),
            TaskState::NeedsDecision,
        ),
        (
            "accepted",
            0,
            json!(true),
            Some("valid"),
            TaskState::Succeeded,
        ),
        (
            "rejected",
            1,
            json!(true),
            Some("valid"),
            TaskState::Succeeded,
        ),
        (
            "needs_work",
            1,
            json!(true),
            Some("valid"),
            TaskState::Succeeded,
        ),
        (
            "accepted",
            1,
            json!(true),
            Some("valid"),
            TaskState::NeedsDecision,
        ),
        (
            "accepted",
            0,
            json!(true),
            Some("malformedFull"),
            TaskState::NeedsDecision,
        ),
        (
            "accepted",
            0,
            json!(true),
            Some("malformedVerdict"),
            TaskState::NeedsDecision,
        ),
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        fixture(&root);
        let mut db = noko_store_sqlite::schema::open(&root).unwrap();
        let txn = db
            .connection_mut()
            .transaction_with_behavior(Immediate)
            .unwrap();
        let tx = Tx::new(&txn);
        update_policy(&tx, |task| {
            if old_count != 0 && old_decision != "accepted" {
                task.guard.convergence = Some(noko_work::task::ConvergenceGuard {
                    max_gate_visits: Some(3),
                    max_repeated_finding_rounds: Some(2),
                });
            }
            task.completion.gates.push(GateDeclaration {
                id: "quality".into(),
                step_id: "gate-step".into(),
                required: true,
            });
            task.completion.acceptance.push(AcceptanceCriterion {
                id: "gate-approval".into(),
                statement: "fixture".into(),
                gate_ids: vec!["quality".into()],
            });
        });
        let mut first = gate_execution(0);
        first.accepted_output =
            Some(json!({"loopGate":{"acceptance":{"met":old_decision == "accepted"}}}));
        let mut latest = gate_execution(0);
        latest.execution_id =
            noko_session::model::ExecutionId::new("latest-gate-execution").unwrap();
        latest.accepted_output = Some(json!({"loopGate":{"acceptance":{"met":new_met}}}));
        let mut completed = snapshot(SOURCE_SESSION, SessionStatus::Completed);
        completed.executions.extend([first, latest]);
        let mut prior = completed.clone();
        prior.status = SessionStatus::Running;
        session::save(&tx, &prior).unwrap();
        let insert_gate = |id, execution_id, decision, count, variant| {
            let mut evidence = json!({"kind":"gate","payload":{"gateId":"quality","stepId":"gate-step",
                "stepExecutionId":execution_id,"decision":decision,"blockingFindingCount":count,
                "acceptance":{"met":decision=="accepted"}}});
            match variant {
                "malformedFull" => evidence["payload"]["blockingFindings"] = json!("invalid list"),
                "malformedVerdict" => evidence["payload"]["acceptance"]["met"] = json!("true"),
                _ => {}
            }
            txn.execute(
                "INSERT INTO work_evidence VALUES(?1,'task',?2,?3)",
                params![id, SOURCE_SESSION, evidence.to_string()],
            )
            .unwrap();
        };
        insert_gate(
            "old-gate",
            "gate-execution",
            old_decision,
            old_count,
            "valid",
        );
        if let Some(variant) = latest_gate {
            insert_gate(
                "latest-gate",
                "latest-gate-execution",
                "accepted",
                0,
                variant,
            );
        }
        let attempt = AttemptId::new(PREDECESSOR).unwrap();
        let result = report::reconcile(&tx, source_report(&attempt, &completed, None)).unwrap();
        assert_eq!(
            result.task_state, expected,
            "old decision {old_decision}, latest record {latest_gate:?}, verdict {new_met}"
        );
        assert_eq!(
            result.decision_kind.as_deref(),
            (expected == TaskState::Succeeded).then_some("accept")
        );
        txn.commit().unwrap();
    }
}

#[path = "../src/workstore/report/suspension_tests.rs"]
mod suspension_tests;

#[path = "remote_handover/pending.rs"]
mod pending;

#[path = "remote_handover/snapshotless_release.rs"]
mod snapshotless_release;
