#![forbid(unsafe_code)]

mod common;
mod work_task_support;

#[test]
fn task_decide_reject_success() {
    use noko_work::{
        attempt::{Attempt, AttemptEntry},
        enums::{AttemptState, TaskState},
        ids::{AttemptId, IntentId, TaskId},
        task::Task,
    };
    let env = common::config_db::IsolatedNokoEnv::new();
    let root = env.root();
    let store_path = work_task_support::seed_store(root, false, 0);
    let database = store_path.join("runtime-message-log.sqlite");
    let config = env.default_config_toml().replace(
        &format!(
            "database = {:?}",
            env.database_path().to_string_lossy().as_ref()
        ),
        &format!("database = {:?}", database.to_string_lossy().as_ref()),
    );
    env.set_config(&config);
    let db = noko_store_sqlite::schema::open(&store_path).unwrap();
    let conn = db.connection();
    let mut task = Task::new(
        TaskId::new("task-1").unwrap(),
        IntentId::new("intent-1").unwrap(),
        "fixture".into(),
        "fixture".into(),
    );
    task.state = TaskState::NeedsDecision;
    task.version = 3;
    task.fence = 2;
    conn.execute("UPDATE work_tasks SET version=3, fence=2, state='needsDecision', payload_json=?1 WHERE id='task-1'", [serde_json::to_string(&task).unwrap()]).unwrap();
    let attempt = Attempt {
        id: AttemptId::new("attempt").unwrap(),
        task_id: task.id,
        generation: 1,
        session_id: "session".into(),
        entry: AttemptEntry::Start,
        lineage: None,
        isolation: None,
        state: AttemptState::Reconciled,
        outcome: None,
        launch: None,
        judged_attempt_id: None,
        takeover_lineage: None,
        superseded_by_fence: Some(2),
    };
    conn.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,payload_json,superseded_by_fence) VALUES('session','attempt','task-1','reconciled',1,?1,2)", [serde_json::to_string(&attempt).unwrap()]).unwrap();
    drop(db);
    let output = env
        .command()
        .args([
            "task",
            "decide",
            "task-1",
            "--reject",
            "--expected-version",
            "3",
        ])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["decision"], "reject");
    let db = noko_store_sqlite::schema::open(&store_path).unwrap();
    let state: String = db
        .connection()
        .query_row(
            "SELECT state FROM work_tasks WHERE id='task-1'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(state, "failed");
}

#[test]
fn task_answer_success() {
    use noko_work::{
        enums::TaskState,
        handover::model::{HandoverContract, HandoverPacket},
        ids::{IntentId, TaskId},
        task::Task,
    };
    let env = common::config_db::IsolatedNokoEnv::new();
    let root = env.root();
    let store_path = work_task_support::seed_store(root, false, 0);
    let database = store_path.join("runtime-message-log.sqlite");
    let config = env.default_config_toml().replace(
        &format!(
            "database = {:?}",
            env.database_path().to_string_lossy().as_ref()
        ),
        &format!("database = {:?}", database.to_string_lossy().as_ref()),
    );
    env.set_config(&config);
    let db = noko_store_sqlite::schema::open(&store_path).unwrap();
    let conn = db.connection();
    let mut task = Task::new(
        TaskId::new("task-1").unwrap(),
        IntentId::new("intent-1").unwrap(),
        "fixture".into(),
        "fixture".into(),
    );
    task.state = TaskState::Waiting;
    conn.execute(
        "UPDATE work_tasks SET state='waiting', payload_json=?1 WHERE id='task-1'",
        [serde_json::to_string(&task).unwrap()],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO work_attempts(session_id) VALUES ('session')",
        [],
    )
    .unwrap();
    let mut packet = HandoverPacket::new(HandoverContract {
        guard_policy: serde_json::json!({}),
        properties: serde_json::Map::new(),
    });
    packet
        .properties
        .insert("id".into(), serde_json::json!("handover"));
    packet
        .properties
        .insert("taskId".into(), serde_json::json!("task-1"));
    packet
        .properties
        .insert("fromAttemptId".into(), serde_json::json!("attempt"));
    packet
        .properties
        .insert("fromSessionId".into(), serde_json::json!("session"));
    packet.properties.insert("questions".into(), serde_json::json!([{"id":"approval","answerSchema":{"type":"object","required":["approved"]}}]));
    let packet = packet.sealed().unwrap();
    conn.execute("INSERT INTO work_handovers(id,task_id,session_id,payload_json,digest,status) VALUES ('handover','task-1','session',?1,?2,'sealed')", [serde_json::to_string(&packet).unwrap(), packet.digest]).unwrap();
    drop(db);
    let output = env
        .command()
        .args([
            "task",
            "answer",
            "task-1",
            "--question",
            "approval",
            "--answer-json",
            r#"{"approved":true}"#,
        ])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let db = noko_store_sqlite::schema::open(&store_path).unwrap();
    let state: String = db
        .connection()
        .query_row(
            "SELECT state FROM work_tasks WHERE id='task-1'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(state, "scheduled");
}

#[test]
fn session_handover_success() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let root = env.root();
    let store_path = work_task_support::seed_store(root, false, 0);
    let database = store_path.join("runtime-message-log.sqlite");
    let config = env.default_config_toml().replace(
        &format!(
            "database = {:?}",
            env.database_path().to_string_lossy().as_ref()
        ),
        &format!("database = {:?}", database.to_string_lossy().as_ref()),
    );
    env.set_config(&config);
    let db = noko_store_sqlite::schema::open(&store_path).unwrap();
    db.connection().execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation) VALUES ('session','attempt','task-1','running',1)", []).unwrap();
    drop(db);
    let output = env
        .command()
        .args(["session", "handover", "session", "--reason", "manual"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let request: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(request["taskId"], "task-1");
    assert_eq!(request["attemptId"], "attempt");
    let db = noko_store_sqlite::schema::open(&store_path).unwrap();
    let count: i64 = db
        .connection()
        .query_row(
            "SELECT count(*) FROM work_handover_requests WHERE session_id='session' AND consumed=0",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
}
