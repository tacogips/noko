use super::*;
use std::{
    io::Write,
    os::unix::fs::PermissionsExt,
    process::{Command, Stdio},
};

#[tokio::test]
async fn converted_riela_suspended_and_killed_sessions_fail_closed_before_dispatch() {
    for (sql, expected) in [
        (
            include_str!("../../../../../../../testdata/golden/interop/b-resume/suspended.sql"),
            include_str!("../../../../../../../testdata/golden/interop/b-resume/suspended.json"),
        ),
        (
            include_str!("../../../../../../../testdata/golden/interop/b-resume/killed.sql"),
            include_str!("../../../../../../../testdata/golden/interop/b-resume/killed.json"),
        ),
    ] {
        let base = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../target")
            .canonicalize()
            .unwrap();
        let dir = tempfile::tempdir_in(base).unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = dir.path().join("runtime-message-log.sqlite");
        let mut child = Command::new("sqlite3")
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", dir.path())
            .arg(&path)
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(sql.as_bytes())
            .unwrap();
        assert!(child.wait().unwrap().success());
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        // Riela generation-13 schemas use stored generated columns, which the
        // Turso engine refuses to load: imported sessions now fail closed at
        // admission, before any session is loaded or any node is dispatched.
        let capture: Value = serde_json::from_str(expected).unwrap();
        assert!(capture["session_id"].as_str().is_some());
        let before = std::fs::read(&path).unwrap();
        let error = match noko_store_sqlite::schema::open(dir.path()) {
            Ok(_) => panic!("a Riela generation-13 store must not be admitted"),
            Err(error) => error.to_string(),
        };
        assert!(error.contains("generated columns"), "{error}");
        assert_eq!(std::fs::read(&path).unwrap(), before);
    }
}
