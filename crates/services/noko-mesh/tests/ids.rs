use noko_mesh::ids::*;
#[test]
fn mesh_ids_roundtrip_and_reject_invalid() {
    let id: MeshTaskId = format!("env-1/{}", uuid::Uuid::now_v7()).parse().unwrap();
    assert_eq!(
        serde_json::from_str::<MeshTaskId>(&serde_json::to_string(&id).unwrap()).unwrap(),
        id
    );
    assert!("-bad".parse::<EnvId>().is_err());
    assert!("bad peer".parse::<TailcatPeerId>().is_err());
    assert!("0".parse::<MeshAttemptId>().is_err());
    assert!(serde_json::from_str::<MeshAttemptId>("0").is_err());
    assert!(
        "env/00000000-0000-4000-8000-000000000000"
            .parse::<MeshTaskId>()
            .is_err()
    );
    assert_eq!("sub".parse::<NodeRole>().unwrap().to_string(), "sub");
    assert!(
        "00000000-0000-7000-0000-000000000000"
            .parse::<RepBotId>()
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
    let db = noko_mesh::db::open(&path, &clock).unwrap();
    assert_eq!(db.user_version().unwrap(), 8);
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
        .pragma_update(None, "user_version", 9)
        .unwrap();
    drop(db);
    assert!(matches!(
        noko_mesh::db::open(&path, &clock),
        Err(noko_mesh::db::OpenError::Database(
            noko_sqlitex::SqlitexError::FutureSchemaVersion {
                found: 9,
                max_supported: 8
            }
        ))
    ));
}
