mod test_db;
use chrono::DateTime;
use noko_session::outputschema::ValidatorOptions;
use noko_sqlitex::turso::{Connection, TransactionBehavior, params};
use noko_store_sqlite::Tx;
use noko_work::enums::TaskState;
use noko_work::error::WorkStoreError;
use noko_work::handover::model::{HandoverContract, HandoverPacket};
use noko_work::ids::{DecisionId, HandoverId, IntentId, TaskId};
use noko_work::records::{Decision, DecisionKind, DecisionProducer};
use noko_work::task::Task;
use noko_work::workstore::{
    handover::{self, AnswerIds},
    schema,
};
use serde_json::{Map, Value, json};
use test_db::TestDb;

fn fixture() -> TestDb {
    let mut conn = TestDb::open_in_memory().unwrap();
    conn.execute_batch("PRAGMA user_version=13; CREATE TABLE work_attempts(session_id TEXT PRIMARY KEY); CREATE TABLE work_cancellations(session_id TEXT PRIMARY KEY,pending INTEGER NOT NULL DEFAULT 0,pending_handover INTEGER NOT NULL DEFAULT 0);").unwrap();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    schema::initialize(
        &Tx::new(&transaction),
        std::path::Path::new("runtime-message-log.sqlite"),
    )
    .unwrap();
    let mut task = Task::new(
        TaskId::new("task").unwrap(),
        IntentId::new("intent").unwrap(),
        "title".into(),
        "instruction".into(),
    );
    task.state = TaskState::Waiting;
    transaction
        .execute(
            "INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}')",
            [],
        )
        .unwrap();
    transaction.execute("INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES ('task','intent',1,0,'waiting',?1)", params![serde_json::to_string(&task).unwrap()]).unwrap();
    transaction
        .execute(
            "INSERT INTO work_attempts(session_id) VALUES ('session')",
            [],
        )
        .unwrap();
    let mut packet = HandoverPacket::new(HandoverContract {
        guard_policy: json!({}),
        properties: Map::new(),
    });
    packet.properties.insert("taskId".into(), json!("task"));
    packet
        .properties
        .insert("fromAttemptId".into(), json!("attempt"));
    packet
        .properties
        .insert("fromSessionId".into(), json!("session"));
    packet.properties.insert("questions".into(), json!([{"id":"approval", "answerSchema":{"type":"object", "$defs":{"approval":{"required":["approved"]}}, "$ref":"#/$defs/approval"}}]));
    let packet = packet.sealed().unwrap();
    transaction.execute("INSERT INTO work_handovers(id,task_id,session_id,payload_json,digest,status) VALUES ('handover','task','session',?1,?2,'sealed')", params![serde_json::to_string(&packet).unwrap(), packet.digest]).unwrap();
    transaction.commit().unwrap();
    conn
}

fn decision(answer: Value) -> Decision {
    Decision {
        id: DecisionId::new("decision").unwrap(),
        task_id: TaskId::new("task").unwrap(),
        attempt_id: None,
        producer: DecisionProducer::Human,
        kind: DecisionKind::Answer {
            handover_id: HandoverId::new("handover").unwrap(),
            question_id: "approval".into(),
            answer,
        },
        reason: String::new(),
        caused_by: Vec::new(),
        created_at: DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
            .unwrap()
            .to_utc(),
    }
}

fn counts(conn: &Connection) -> (i64, i64, i64, String, i64) {
    conn.query_row("SELECT (SELECT count(*) FROM work_decisions),(SELECT count(*) FROM work_evidence),(SELECT count(*) FROM work_pending_reservations),state,version FROM work_tasks WHERE id='task'", [], |row| Ok((row.get(0)?,row.get(1)?,row.get(2)?,row.get(3)?,row.get(4)?))).unwrap()
}

#[test]
fn invalid_answers_do_not_write_and_valid_answer_schedules_atomically() {
    let mut conn = fixture();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    let options = ValidatorOptions::default();
    for value in [json!(true), json!("ok"), json!(42), json!([1]), Value::Null] {
        assert!(matches!(
            handover::record_answer(
                &tx,
                &decision(value),
                AnswerIds {
                    evidence_id: "evidence",
                    reservation_id: "reservation"
                },
                &options
            ),
            Err(WorkStoreError::AnswerMustBeObject)
        ));
        assert_eq!(counts(tx.connection()), (0, 0, 0, "waiting".into(), 1));
    }
    assert!(matches!(
        handover::record_answer(
            &tx,
            &decision(json!({})),
            AnswerIds {
                evidence_id: "evidence",
                reservation_id: "reservation"
            },
            &options
        ),
        Err(WorkStoreError::AnswerSchemaRejected(_))
    ));
    assert_eq!(counts(tx.connection()), (0, 0, 0, "waiting".into(), 1));
    handover::record_answer(
        &tx,
        &decision(json!({"approved":true})),
        AnswerIds {
            evidence_id: "evidence",
            reservation_id: "reservation",
        },
        &options,
    )
    .unwrap();
    assert_eq!(counts(tx.connection()), (1, 1, 1, "scheduled".into(), 2));
    transaction.commit().unwrap();
}

#[test]
fn insert_failure_rolls_back_answer_even_if_outer_transaction_commits() {
    let mut conn = fixture();
    conn.execute(
        "INSERT INTO work_evidence(id,task_id,payload_json) VALUES ('evidence','task','{}')",
        [],
    )
    .unwrap();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    assert!(
        handover::record_answer(
            &tx,
            &decision(json!({"approved":true})),
            AnswerIds {
                evidence_id: "evidence",
                reservation_id: "reservation"
            },
            &ValidatorOptions::default()
        )
        .is_err()
    );
    transaction.commit().unwrap();
    assert_eq!(counts(&conn), (0, 1, 0, "waiting".into(), 1));
}

#[test]
fn tampered_digest_blocks_answer_before_mutation() {
    let mut conn = fixture();
    conn.execute("UPDATE work_handovers SET digest='bad'", [])
        .unwrap();
    let transaction = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    assert!(matches!(
        handover::record_answer(
            &tx,
            &decision(json!({"approved":true})),
            AnswerIds {
                evidence_id: "evidence",
                reservation_id: "reservation"
            },
            &ValidatorOptions::default()
        ),
        Err(WorkStoreError::HandoverDigestMismatch)
    ));
    assert_eq!(counts(tx.connection()), (0, 0, 0, "waiting".into(), 1));
}

#[cfg(unix)]
#[test]
fn missing_store_reads_create_no_database_or_sidecars() {
    use std::os::unix::fs::PermissionsExt;
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let root_path = root.path().canonicalize().unwrap();
    assert!(
        handover::latest_answer(&root_path, "handover", "approval")
            .unwrap()
            .is_none()
    );
    assert!(
        handover::load_handover(&root_path, "handover")
            .unwrap()
            .is_none()
    );
    assert_eq!(std::fs::read_dir(&root_path).unwrap().count(), 0);
}
