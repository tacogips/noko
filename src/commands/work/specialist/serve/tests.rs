use super::*;
use crate::commands::work::specialist::transport::{
    HttpRequest, HttpResponse, MatrixAuth, SpecialistHttpTransport,
};
use noko_sqlitex::turso::params;
use std::{future::Future, pin::Pin, sync::Mutex};

struct Stub {
    requests: Mutex<Vec<(String, String)>>,
    fail: bool,
}
impl SpecialistHttpTransport for Stub {
    fn send<'a>(
        &'a self,
        request: HttpRequest,
    ) -> Pin<Box<dyn Future<Output = Result<HttpResponse, ()>> + Send + 'a>> {
        self.requests
            .lock()
            .unwrap()
            .push((request.method.into(), request.url.clone()));
        let fail = self.fail;
        Box::pin(async move {
            if fail {
                return Err(());
            }
            let body = if request.method == "GET" {
                if request.url.contains("since=") {
                    r#"{"next_batch":"next2","rooms":{}}"#
                } else {
                    r#"{"next_batch":"next1","rooms":{"join":{"room":{"timeline":{"events":[{"type":"m.room.message","event_id":"$one","sender":"actor","content":{"body":"do work"}}]}}}}}"#
                }
            } else {
                r#"{"event_id":"$delivered"}"#
            };
            Ok(HttpResponse {
                status: 200,
                retry_after: None,
                body: body.as_bytes().to_vec(),
            })
        })
    }
}
struct Runner;
impl SpecialistRunner for Runner {
    fn preflight(&self, _: &Path) -> Result<(), String> {
        Ok(())
    }
    fn run<'a>(
        &'a self,
        payload: &'a str,
        _: noko_session::SessionId,
        _: &'a Path,
        _: tokio_util::sync::CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), String>> + Send + 'a>> {
        Box::pin(async move {
            assert_eq!(
                serde_json::from_str::<serde_json::Value>(payload).unwrap()["workflow"],
                "sample"
            );
            Ok(())
        })
    }
}
#[tokio::test]
async fn live_pass_routes_executes_delivers_and_resumes_cursor() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::write(root.join("config"), "{}").unwrap();
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    );
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().unwrap();
    let auth = MatrixAuth {
        homeserver: url::Url::parse("https://example.invalid").unwrap(),
        token: "invented-token".into(),
        room_id: "room".into(),
        account_id: "account".into(),
        local_user_id: "self".into(),
    };
    let stub = Stub {
        requests: Mutex::new(Vec::new()),
        fail: false,
    };
    let opts = BTreeMap::from([
        ("once".into(), "true".into()),
        ("workflow".into(), "sample".into()),
        ("specialist-config".into(), "config".into()),
    ]);
    let run = || {
        live_service(
            &store,
            &opts,
            &root,
            &Runner,
            Some(&auth),
            None,
            ("test", 1),
            tokio_util::sync::CancellationToken::new(),
            &stub,
        )
    };
    let first = run().await.unwrap();
    assert_eq!(first["acceptedInbound"].as_array().unwrap().len(), 1);
    assert_eq!(first["continuations"].as_array().unwrap().len(), 1);
    assert_eq!(first["executed"].as_array().unwrap().len(), 1);
    assert!(!first["deliveries"].as_array().unwrap().is_empty());
    assert_eq!(
        store
            .immediate(|tx| Ok(status_reply::get_cursor_tx(tx, "matrix")?))
            .unwrap()
            .as_deref(),
        Some("next1")
    );
    run().await.unwrap();
    let requests = stub.requests.lock().unwrap();
    assert!(requests.iter().any(|(method, _)| method == "PUT"));
    assert!(
        requests
            .iter()
            .any(|(method, url)| method == "GET" && url.contains("since=next1"))
    );
}
#[tokio::test]
async fn lane_error_does_not_expose_token() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    );
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().unwrap();
    let auth = MatrixAuth {
        homeserver: url::Url::parse("https://example.invalid").unwrap(),
        token: "invented-token".into(),
        room_id: "room".into(),
        account_id: "account".into(),
        local_user_id: "self".into(),
    };
    let stub = Stub {
        requests: Mutex::new(Vec::new()),
        fail: true,
    };
    let opts = BTreeMap::from([("once".into(), "true".into())]);
    let error = live_service(
        &store,
        &opts,
        &root,
        &Runner,
        Some(&auth),
        None,
        ("test", 1),
        tokio_util::sync::CancellationToken::new(),
        &stub,
    )
    .await
    .unwrap_err();
    assert_eq!(error, "specialist serve failed: <redacted>");
    assert!(!error.contains(&auth.token));
}

struct NeverRunner;
impl SpecialistRunner for NeverRunner {
    fn preflight(&self, _: &Path) -> Result<(), String> {
        Ok(())
    }
    fn run<'a>(
        &'a self,
        _: &'a str,
        _: noko_session::SessionId,
        _: &'a Path,
        _: tokio_util::sync::CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), String>> + Send + 'a>> {
        Box::pin(async { panic!("unsafe dispatch must not run") })
    }
}

#[tokio::test]
async fn cancelled_prepared_and_orphaned_running_dispatches_are_not_run() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    );
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().unwrap();
    store.immediate(|tx| {
        for (id, state) in [("cancelled-task", "prepared"), ("orphan-task", "running")] {
            store.ingest_request_tx(tx, id, "principal", b"{}", chrono::Utc::now())?;
            status_reply::enqueue_continuation_tx(tx, id, id, r#"{"workflow":"sample"}"#)?;
            let child = format!("child-{id}");
            tx.connection().execute("INSERT INTO specialist_dispatches(dispatch_id,task_id,child_session_id,state,launch_phase) VALUES(?1,?1,?2,?3,0)", params![id, child.as_str(), state])?;
        }
        store.ingest_request_tx(tx, "queued-cancel", "principal", b"{}", chrono::Utc::now())?;
        store.transition_tx(tx, "queued-cancel", 0, noko_specialist::store::TaskState::Queued, noko_specialist::store::TaskState::CancelRequested, chrono::Utc::now())?;
        store.transition_tx(tx, "cancelled-task", 0, noko_specialist::store::TaskState::Queued, noko_specialist::store::TaskState::CancelRequested, chrono::Utc::now())?;
        store.transition_tx(tx, "orphan-task", 0, noko_specialist::store::TaskState::Queued, noko_specialist::store::TaskState::Running, chrono::Utc::now())?;
        Ok(())
    }).unwrap();
    let opts = BTreeMap::from([("once".into(), "true".into())]);
    let stub = Stub {
        requests: Mutex::new(Vec::new()),
        fail: false,
    };
    let result = live_service(
        &store,
        &opts,
        &root,
        &NeverRunner,
        None,
        None,
        ("test", 1),
        tokio_util::sync::CancellationToken::new(),
        &stub,
    )
    .await
    .unwrap();
    assert!(result["executed"].as_array().unwrap().is_empty());
    let queued_state: String = store
        .immediate(|tx| {
            Ok(tx.connection().query_row(
                "SELECT state FROM specialist_tasks WHERE task_id='queued-cancel'",
                [],
                |row| row.get(0),
            )?)
        })
        .unwrap();
    assert_eq!(queued_state, "cancelled");
    let states = store.immediate(|tx| {
        let mut stmt = tx.connection().prepare("SELECT t.task_id,t.state,d.state FROM specialist_tasks t JOIN specialist_dispatches d ON d.task_id=t.task_id ORDER BY t.task_id")?;
        let rows = stmt.query_map([], |row| Ok((row.get::<_,String>(0)?, row.get::<_,String>(1)?, row.get::<_,String>(2)?)))?.collect::<Result<Vec<_>,_>>()?;
        Ok(rows)
    }).unwrap();
    assert_eq!(
        states,
        vec![
            (
                "cancelled-task".into(),
                "cancelled".into(),
                "completed".into()
            ),
            (
                "orphan-task".into(),
                "running".into(),
                "recovery_required".into()
            )
        ]
    );
}

struct SlowRunner;
impl SpecialistRunner for SlowRunner {
    fn preflight(&self, _: &Path) -> Result<(), String> {
        Ok(())
    }
    fn run<'a>(
        &'a self,
        _: &'a str,
        _: noko_session::SessionId,
        _: &'a Path,
        _: tokio_util::sync::CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), String>> + Send + 'a>> {
        Box::pin(async {
            tokio::time::sleep(std::time::Duration::from_millis(6200)).await;
            Ok(())
        })
    }
}

#[tokio::test]
async fn once_renews_lease_during_slow_dispatch() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::write(root.join("scenario.json"), r#"{"events":[{"id":"event","taskId":"task","payload":{"workflow":"sample"},"cursor":"one"}]}"#).unwrap();
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    );
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().unwrap();
    let opts = BTreeMap::from([
        ("once".into(), "true".into()),
        ("mock-scenario".into(), "scenario.json".into()),
    ]);
    let env = noko_sandbox::EnvMap::default();
    let pass = serve(
        &store,
        &opts,
        &root,
        &SlowRunner,
        &env,
        &root,
        tokio_util::sync::CancellationToken::new(),
    );
    let contender = async {
        tokio::time::sleep(std::time::Duration::from_millis(5500)).await;
        let now = chrono::Utc::now();
        assert!(
            store
                .acquire_lease(
                    "noko-specialist",
                    "contender",
                    now,
                    now + chrono::Duration::seconds(5)
                )
                .unwrap()
                .is_none()
        );
    };
    let (result, ()) = tokio::join!(pass, contender);
    assert_eq!(result.unwrap()["executed"].as_array().unwrap().len(), 1);
}

struct CancelledIntake {
    entered: tokio::sync::Notify,
    cancel: tokio_util::sync::CancellationToken,
    requests: std::sync::atomic::AtomicUsize,
}

impl SpecialistHttpTransport for CancelledIntake {
    fn send<'a>(
        &'a self,
        _: HttpRequest,
    ) -> Pin<Box<dyn Future<Output = Result<HttpResponse, ()>> + Send + 'a>> {
        Box::pin(async move {
            self.requests
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            self.entered.notify_one();
            self.cancel.cancelled().await;
            // Allow a second interval tick to become ready before the lane resumes.
            tokio::time::sleep(std::time::Duration::from_millis(300)).await;
            Err(())
        })
    }
}

#[tokio::test]
async fn external_cancellation_during_intake_exits_cleanly_without_retry() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    );
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().unwrap();
    let now = chrono::Utc::now();
    let generation = store
        .acquire_lease(
            "noko-specialist",
            "test",
            now,
            now + chrono::Duration::seconds(5),
        )
        .unwrap()
        .unwrap();
    let auth = MatrixAuth {
        homeserver: url::Url::parse("https://example.invalid").unwrap(),
        token: "invented-token".into(),
        room_id: "room".into(),
        account_id: "account".into(),
        local_user_id: "self".into(),
    };
    let cancel = tokio_util::sync::CancellationToken::new();
    let transport = CancelledIntake {
        entered: tokio::sync::Notify::new(),
        cancel: cancel.clone(),
        requests: std::sync::atomic::AtomicUsize::new(0),
    };
    let opts = BTreeMap::new();
    let service = live_service(
        &store,
        &opts,
        &root,
        &Runner,
        Some(&auth),
        None,
        ("test", generation.generation),
        cancel.clone(),
        &transport,
    );
    let shutdown = async {
        transport.entered.notified().await;
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(service, shutdown);
    assert!(result.is_ok(), "{result:?}");
    assert_eq!(
        transport.requests.load(std::sync::atomic::Ordering::SeqCst),
        1
    );
}
