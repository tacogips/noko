use noko_orchestrator::ids::*;
#[test]
fn orchestrator_ids_roundtrip_and_reject_invalid() {
    let v7 = uuid::Uuid::now_v7().to_string();
    let id: DroneId = v7.parse().unwrap();
    assert_eq!(
        serde_json::from_str::<DroneId>(&serde_json::to_string(&id).unwrap()).unwrap(),
        id
    );
    assert!(
        "00000000-0000-4000-8000-000000000000"
            .parse::<DroneId>()
            .is_err()
    );
    assert!("0".parse::<AttemptId>().is_err());
    assert!(serde_json::from_str::<AttemptId>("0").is_err());
    assert!("request_1.test".parse::<EscalationRequestId>().is_ok());
    assert!("bad request".parse::<EscalationRequestId>().is_err());
    assert!(serde_json::from_str::<EscalationRequestId>("\"bad request\"").is_err());
    assert!(
        "00000000-0000-7000-0000-000000000000"
            .parse::<DroneId>()
            .is_err()
    );
}

#[cfg(unix)]
#[test]
fn database_initialization_and_future_version() {
    use std::os::unix::fs::PermissionsExt;
    let temporary = tempfile::tempdir().unwrap();
    let parent = temporary.path().canonicalize().unwrap().join("private");
    let path = parent.join("service.sqlite");
    let clock = noko_clock::SystemClock;
    let db = noko_orchestrator::db::open(&path, &clock).unwrap();
    assert_eq!(db.user_version().unwrap(), 15);
    for table in [
        "research_close_hooks",
        "inbox_drone_dispatch",
        "direct_task_dispatch",
    ] {
        let count: i64 = db
            .connection()
            .query_row(
                "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1",
                [table],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 1);
    }
    assert_eq!(db.journal_mode().unwrap().to_ascii_lowercase(), "wal");
    let foreign_keys: i64 = db
        .connection()
        .query_row("PRAGMA foreign_keys", [], |row| row.get(0))
        .unwrap();
    assert_eq!(foreign_keys, 1);
    assert_eq!(
        std::fs::metadata(&parent).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    db.connection()
        .pragma_update(None, "user_version", 16)
        .unwrap();
    drop(db);
    assert!(matches!(
        noko_orchestrator::db::open(&path, &clock),
        Err(noko_orchestrator::db::OpenError::Database(
            noko_sqlitex::SqlitexError::FutureSchemaVersion {
                found: 16,
                max_supported: 15
            }
        ))
    ));
}
