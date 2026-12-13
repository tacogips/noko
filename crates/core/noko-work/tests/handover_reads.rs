mod test_db;
use noko_sqlitex::turso::params;
use noko_work::error::WorkStoreError;
use noko_work::handover::model::{HandoverContract, HandoverPacket};
use noko_work::workstore::handover::{awaiting_handovers, latest_handover, load_handover};
use serde_json::{Map, json};
use test_db::TestDb;

fn packet(task: &str, created: &str) -> HandoverPacket {
    let mut packet = HandoverPacket::new(HandoverContract {
        guard_policy: json!({}),
        properties: Map::new(),
    });
    packet.properties.insert("taskId".into(), json!(task));
    packet.properties.insert("createdAt".into(), json!(created));
    packet.sealed().unwrap()
}

#[test]
fn missing_store_is_read_only() {
    let root_dir = tempfile::tempdir().unwrap();
    let root = root_dir.path().canonicalize().unwrap();
    assert!(latest_handover(&root, "task").unwrap().is_none());
    assert!(awaiting_handovers(&root).unwrap().is_empty());
    assert_eq!(std::fs::read_dir(&root).unwrap().count(), 0);
}

#[test]
fn disk_reads_select_latest_and_check_integrity() {
    let root_dir = tempfile::tempdir().unwrap();
    let root = root_dir.path().canonicalize().unwrap();
    let path = root.join("runtime-message-log.sqlite");
    let conn = TestDb::open(&path).unwrap();
    conn.execute_batch("PRAGMA user_version=13; CREATE TABLE work_tasks(id TEXT PRIMARY KEY, state TEXT NOT NULL); CREATE TABLE work_handovers(id TEXT PRIMARY KEY,task_id TEXT NOT NULL,session_id TEXT,payload_json TEXT NOT NULL,digest TEXT NOT NULL,status TEXT NOT NULL); INSERT INTO work_tasks VALUES('task','waiting'),('done','succeeded');").unwrap();
    for (id, task, time) in [
        ("old", "task", "2026-01-01T00:00:00.000Z"),
        ("new", "task", "2026-01-02T00:00:00.000Z"),
        ("terminal", "done", "2026-01-03T00:00:00.000Z"),
    ] {
        let packet = packet(task, time);
        conn.execute(
            "INSERT INTO work_handovers VALUES(?1,?2,NULL,?3,?4,'sealed')",
            params![
                id,
                task,
                serde_json::to_string(&packet).unwrap(),
                packet.digest
            ],
        )
        .unwrap();
    }
    let latest = latest_handover(&root, "task").unwrap().unwrap();
    assert_eq!(
        latest.packet.properties["createdAt"],
        "2026-01-02T00:00:00.000Z"
    );
    assert_eq!(
        awaiting_handovers(&root)
            .unwrap()
            .iter()
            .map(|value| value.id.as_str())
            .collect::<Vec<_>>(),
        ["new"]
    );
    assert!(latest_handover(&root, "unknown").unwrap().is_none());
    conn.execute("UPDATE work_handovers SET digest='bad' WHERE id='new'", [])
        .unwrap();
    assert!(matches!(
        latest_handover(&root, "task"),
        Err(WorkStoreError::HandoverDigestMismatch)
    ));
    assert!(matches!(
        awaiting_handovers(&root),
        Err(WorkStoreError::HandoverDigestMismatch)
    ));
    let wrong = packet("other", "2026-01-02T00:00:00.000Z");
    conn.execute(
        "UPDATE work_handovers SET payload_json=?1,digest=?2 WHERE id='new'",
        params![serde_json::to_string(&wrong).unwrap(), wrong.digest],
    )
    .unwrap();
    assert!(matches!(
        load_handover(&root, "new"),
        Err(WorkStoreError::HandoverDigestMismatch)
    ));
}
