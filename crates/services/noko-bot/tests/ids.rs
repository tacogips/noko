use noko_bot::ids::*;
#[test]
fn bot_ids_roundtrip_and_reject_invalid() {
    let v7 = uuid::Uuid::now_v7().to_string();
    let id: BotId = v7.parse().unwrap();
    assert_eq!(
        serde_json::from_str::<BotId>(&serde_json::to_string(&id).unwrap()).unwrap(),
        id
    );
    assert!(
        "00000000-0000-4000-8000-000000000000"
            .parse::<BotId>()
            .is_err()
    );
    assert!("0".parse::<EventSeq>().is_err());
    assert!(serde_json::from_str::<EventSeq>("0").is_err());
    assert!("topic-good-1".parse::<MemoryPartition>().is_ok());
    for s in ["topic-", "topic--bad", "topic-BAD", "bot-other"] {
        assert!(s.parse::<MemoryPartition>().is_err());
    }
    assert!(serde_json::from_str::<MemoryPartition>("\"topic--bad\"").is_err());
    assert_eq!("main".parse::<BotKind>().unwrap().to_string(), "main");
    assert!("knowledge".parse::<BotKind>().is_err());
    assert!(serde_json::from_str::<BotKind>("\"knowledge\"").is_err());
    assert!(
        "00000000-0000-7000-0000-000000000000"
            .parse::<BotId>()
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
    let db = noko_bot::schema::open(&path, &clock).unwrap();
    assert_eq!(db.user_version().unwrap(), 9);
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
        .pragma_update(None, "user_version", 10)
        .unwrap();
    drop(db);
    assert!(matches!(
        noko_bot::schema::open(&path, &clock),
        Err(noko_bot::schema::OpenError::Database(
            noko_sqlitex::SqlitexError::FutureSchemaVersion {
                found: 10,
                max_supported: 9
            }
        ))
    ));
}
