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
        let db = noko_store_sqlite::schema::open(dir.path()).unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(db);
        let capture: Value = serde_json::from_str(expected).unwrap();
        let session = SessionId::new(capture["session_id"].as_str().unwrap()).unwrap();
        let before = store.load(&session).unwrap();
        let driver = Driver {
            dispatches: AtomicUsize::new(0),
            fail_publish: AtomicBool::new(false),
        };
        let runtime = SequentialRun {
            store: &store,
            clock: Arc::new(FakeClock::new(chrono::Utc::now())),
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let mut req = request(&payloads, true, None);
        req.definition = WorkflowDefinition::materialize(
            serde_json::from_value(
                json!({"id": before.workflow_id, "nodes":[{"id":"n", "kind":"agent"}]}),
            )
            .unwrap(),
        )
        .unwrap();
        let result = WorkflowRunner::default()
            .run_sequential(req, &context, session.clone(), &runtime)
            .await;
        assert!(matches!(
            result,
            Err(SequentialRunError::ImportedRielaResumeUnsupported)
        ));
        assert_eq!(driver.dispatches.load(Ordering::SeqCst), 0);
        assert_eq!(store.load(&session).unwrap(), before);
    }
}
