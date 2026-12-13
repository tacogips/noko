use super::*;
use crate::commands::work::specialist::transport::{
    HttpRequest, HttpResponse, MatrixAuth, SpecialistHttpTransport,
};
use chrono::TimeZone;
use noko_sqlitex::turso::params;
use std::{collections::VecDeque, sync::Mutex};

struct Stub {
    responses: Mutex<VecDeque<Result<HttpResponse, ()>>>,
    urls: Mutex<Vec<String>>,
    bodies: Mutex<Vec<Vec<u8>>>,
}
impl SpecialistHttpTransport for Stub {
    fn send<'a>(
        &'a self,
        request: HttpRequest,
    ) -> Pin<Box<dyn Future<Output = Result<HttpResponse, ()>> + Send + 'a>> {
        self.urls.lock().unwrap().push(request.url);
        self.bodies.lock().unwrap().push(request.body);
        let response = self.responses.lock().unwrap().pop_front().unwrap();
        Box::pin(async move { response })
    }
}
fn response(status: u16, body: &str, retry: Option<&str>) -> Result<HttpResponse, ()> {
    Ok(HttpResponse {
        status,
        body: body.as_bytes().to_vec(),
        retry_after: retry.map(str::to_owned),
    })
}
fn stub(responses: Vec<Result<HttpResponse, ()>>) -> Stub {
    Stub {
        responses: Mutex::new(responses.into()),
        urls: Mutex::new(Vec::new()),
        bodies: Mutex::new(Vec::new()),
    }
}
#[tokio::test]
async fn ingested_task_routes_triggered_notifications_to_matrix_and_tracker() {
    use noko_specialist::transport_store::Recipient;

    let dir = tempfile::tempdir().unwrap();
    let db = open(dir.path());
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().unwrap();
    let recipient = Recipient {
        account_id: "account".into(),
        actor_id: "actor".into(),
        room_id: "!room:example".into(),
        thread_id: "$thread".into(),
    };
    assert!(
        store
            .ingest_principal_request("task", &recipient, "work", "$source", b"body", now())
            .unwrap()
    );
    store.claim("task", 0, "owner", 1, now()).unwrap();
    let auth = auth();
    let stub = stub(vec![response(200, r#"{"event_id":"$receipt"}"#, None)]);
    let worker = DeliveryWorker {
        store: &store,
        matrix: Some(MatrixDelivery {
            auth: &auth,
            transport: &stub,
        }),
        tracker: None,
    };
    assert_eq!(worker.deliver_pending(now()).await.unwrap(), 1);
    let rows: Vec<(i64, String, String, Option<String>)> = store.immediate(|tx| {
        let mut stmt = tx.connection().prepare("SELECT seq,destination,state,remote_receipt_id FROM specialist_outbox ORDER BY seq")?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?.collect::<Result<_, _>>()?;
        Ok(rows)
    }).unwrap();
    let chat = &rows[0];
    assert_ne!(chat.1, "tracker");
    assert_eq!(chat.2, "delivered");
    assert_eq!(chat.3.as_deref(), Some("$receipt"));
    assert!(
        rows.iter()
            .any(|row| row.1 == "tracker" && row.2 == "pending")
    );
    let urls = stub.urls.lock().unwrap();
    assert!(urls[0].contains("/rooms/%21room%3Aexample/"));
    assert!(urls[0].ends_with(&format!("/outbox-{}", chat.0)));
    let bodies = stub.bodies.lock().unwrap();
    let body: serde_json::Value = serde_json::from_slice(&bodies[0]).unwrap();
    assert_eq!(body["body"], "task task is queued");
    assert_eq!(body["m.relates_to"]["rel_type"], "m.thread");
    assert_eq!(body["m.relates_to"]["event_id"], "$thread");
}
#[tokio::test]
async fn non_matrix_outbox_records_remain_pending() {
    let dir = tempfile::tempdir().unwrap();
    let db = open(dir.path());
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().unwrap();
    store
        .ingest_request("task", "cli", b"request", now())
        .unwrap();
    let worker = DeliveryWorker {
        store: &store,
        matrix: None,
        tracker: None,
    };
    assert_eq!(worker.deliver_pending(now()).await.unwrap(), 0);
    assert_eq!(row(&store).0, "pending");
}
fn auth() -> MatrixAuth {
    MatrixAuth {
        homeserver: url::Url::parse("https://example.invalid").unwrap(),
        token: "test-token".into(),
        room_id: "!room:example".into(),
        account_id: "account".into(),
        local_user_id: "self".into(),
    }
}
fn now() -> DateTime<Utc> {
    Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).single().unwrap()
}
fn open(root: &std::path::Path) -> noko_store_sqlite::SqliteStore {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root.canonicalize().unwrap()).unwrap(),
    )
}
fn setup(store: &SqliteSpecialistStore<'_>, destination: &str, operation: &str) {
    store.init_schema().unwrap();
    store.immediate(|tx| {
        tx.connection().execute("INSERT INTO specialist_outbox(task_id,destination,payload,created_at,account_id,room_id,operation) VALUES('task',?1,'body','2026-01-01T00:00:00Z','account','!room:example',?2)", params![destination, operation])?;
        Ok(())
    }).unwrap();
}
fn row(store: &SqliteSpecialistStore<'_>) -> (String, Option<String>, Option<String>) {
    store.immediate(|tx| Ok(tx.connection().query_row("SELECT state,remote_receipt_id,next_retry_at FROM specialist_outbox ORDER BY seq LIMIT 1", [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?)))?)).unwrap()
}
#[tokio::test]
async fn missing_tracker_remains_pending() {
    let dir = tempfile::tempdir().unwrap();
    let db = open(dir.path());
    let store = SqliteSpecialistStore::new(&db);
    setup(&store, "tracker", "ownership");
    assert_eq!(
        DeliveryWorker {
            store: &store,
            matrix: None,
            tracker: None
        }
        .deliver_pending(now())
        .await
        .unwrap(),
        0
    );
    assert_eq!(row(&store).0, "pending");
}
#[tokio::test]
async fn successful_delivery_persists_receipt() {
    let dir = tempfile::tempdir().unwrap();
    let db = open(dir.path());
    let store = SqliteSpecialistStore::new(&db);
    setup(&store, "chat", "queued");
    let auth = auth();
    let stub = stub(vec![response(200, r#"{"event_id":"$receipt"}"#, None)]);
    let worker = DeliveryWorker {
        store: &store,
        matrix: Some(MatrixDelivery {
            auth: &auth,
            transport: &stub,
        }),
        tracker: None,
    };
    assert_eq!(worker.deliver_pending(now()).await.unwrap(), 1);
    assert_eq!(
        row(&store),
        ("delivered".into(), Some("$receipt".into()), None)
    );
}
#[tokio::test]
async fn uncertain_result_blocks_following_head() {
    for result in [response(200, "{}", None), Err(())] {
        let dir = tempfile::tempdir().unwrap();
        let db = open(dir.path());
        let store = SqliteSpecialistStore::new(&db);
        setup(&store, "chat", "queued");
        store
            .immediate(|tx| {
                noko_specialist::delivery::enqueue_tx(tx, "task", "chat", "later", now())?;
                Ok(())
            })
            .unwrap();
        let auth = auth();
        let stub = stub(vec![result]);
        let worker = DeliveryWorker {
            store: &store,
            matrix: Some(MatrixDelivery {
                auth: &auth,
                transport: &stub,
            }),
            tracker: None,
        };
        assert_eq!(worker.deliver_pending(now()).await.unwrap(), 1);
        assert_eq!(row(&store).0, "uncertain");
        assert_eq!(
            worker
                .deliver_pending(now() + Duration::hours(1))
                .await
                .unwrap(),
            0
        );
        assert_eq!(stub.urls.lock().unwrap().len(), 1);
    }
}
#[tokio::test]
async fn retry_is_capped_and_reuses_transaction_after_reopening_store() {
    let dir = tempfile::tempdir().unwrap();
    let auth = auth();
    let stub = stub(vec![
        response(429, "", Some("1000")),
        response(200, r#"{"event_id":"$receipt"}"#, None),
    ]);
    {
        let db = open(dir.path());
        let store = SqliteSpecialistStore::new(&db);
        setup(&store, "chat", "queued");
        let worker = DeliveryWorker {
            store: &store,
            matrix: Some(MatrixDelivery {
                auth: &auth,
                transport: &stub,
            }),
            tracker: None,
        };
        assert_eq!(worker.deliver_pending(now()).await.unwrap(), 1);
        assert_eq!(row(&store).2.as_deref(), Some("2026-01-01T00:01:00Z"));
    }
    {
        let db = open(dir.path());
        let store = SqliteSpecialistStore::new(&db);
        let worker = DeliveryWorker {
            store: &store,
            matrix: Some(MatrixDelivery {
                auth: &auth,
                transport: &stub,
            }),
            tracker: None,
        };
        assert_eq!(
            worker
                .deliver_pending(now() + Duration::seconds(60))
                .await
                .unwrap(),
            1
        );
        assert_eq!(row(&store).0, "delivered");
    }
    let urls = stub.urls.lock().unwrap();
    assert_eq!(urls.len(), 2);
    assert_eq!(urls[0], urls[1]);
    assert!(urls[0].ends_with("/outbox-1"));
}
struct Tracker;
impl TrackerTransport for Tracker {
    fn deliver<'a>(
        &'a self,
        _: &'a OutboxHead,
    ) -> Pin<Box<dyn Future<Output = Result<String, RemoteError>> + Send + 'a>> {
        Box::pin(async { Err(RemoteError::Uncertain) })
    }
    fn reconcile<'a>(
        &'a self,
        _: &'a OutboxHead,
    ) -> Pin<Box<dyn Future<Output = Result<Option<String>, RemoteError>> + Send + 'a>> {
        Box::pin(async { Ok(Some("remote-task".into())) })
    }
}
#[tokio::test]
async fn reconciliation_settles_and_maps_tracker_ownership() {
    let dir = tempfile::tempdir().unwrap();
    let db = open(dir.path());
    let store = SqliteSpecialistStore::new(&db);
    setup(&store, "tracker", "ownership");
    let worker = DeliveryWorker {
        store: &store,
        matrix: None,
        tracker: Some(&Tracker),
    };
    assert_eq!(worker.deliver_pending(now()).await.unwrap(), 1);
    assert_eq!(row(&store).0, "uncertain");
    assert_eq!(worker.reconcile_uncertain().await.unwrap(), 1);
    assert_eq!(row(&store).1.as_deref(), Some("remote-task"));
    assert_eq!(row(&store).0, "delivered");
    let mapped: String = store
        .immediate(|tx| {
            Ok(tx.connection().query_row(
                "SELECT remote_task_id FROM specialist_tracker_tasks WHERE task_id='task'",
                [],
                |r| r.get(0),
            )?)
        })
        .unwrap();
    assert_eq!(mapped, "remote-task");
}

#[tokio::test]
async fn control_reply_is_sent_as_plain_text() {
    use noko_specialist::transport_store::Recipient;
    let dir = tempfile::tempdir().unwrap();
    let db = open(dir.path());
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().unwrap();
    let recipient = Recipient {
        account_id: "account".into(),
        actor_id: "actor".into(),
        room_id: "!room:example".into(),
        thread_id: "$thread".into(),
    };
    store
        .ingest_principal_request("request", &recipient, "status", "$event", b"body", now())
        .unwrap();
    store.immediate(|tx| { tx.connection().execute("UPDATE specialist_outbox SET payload=?1,operation='control' WHERE task_id='request'", params![r#"{"message":"No visible tasks."}"#])?; Ok(()) }).unwrap();
    let auth = auth();
    let stub = stub(vec![response(200, r#"{"event_id":"$receipt"}"#, None)]);
    let worker = DeliveryWorker {
        store: &store,
        matrix: Some(MatrixDelivery {
            auth: &auth,
            transport: &stub,
        }),
        tracker: None,
    };
    assert_eq!(worker.deliver_pending(now()).await.unwrap(), 1);
    let requests = stub.bodies.lock().unwrap();
    let body: serde_json::Value = serde_json::from_slice(&requests[0]).unwrap();
    assert_eq!(body["body"], "No visible tasks.");
}
