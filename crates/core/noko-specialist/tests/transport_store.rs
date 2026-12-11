use chrono::{Duration, TimeZone, Utc};
use noko_specialist::{
    delivery, store,
    transport_store::{self, Recipient},
};
use noko_store_sqlite::Tx;
use rusqlite::Connection;

#[test]
fn migration_delivery_fencing_and_stable_ids() {
    let mut conn = Connection::open_in_memory().unwrap();
    conn.execute_batch("CREATE TABLE specialist_outbox (seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL, destination TEXT NOT NULL, payload TEXT NOT NULL, created_at TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'pending', generation INTEGER NOT NULL DEFAULT 0, next_retry_at TEXT, stale_after TEXT); INSERT INTO specialist_outbox(task_id,destination,payload,created_at) VALUES('task','matrix','body','2026-01-01T00:00:00Z');").unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = Tx::new(&transaction);
    delivery::init_outbox_schema_tx(&mut tx).unwrap();
    delivery::init_outbox_schema_tx(&mut tx).unwrap();
    let now = Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).single().unwrap();
    let head = delivery::list_pending_tx(&tx, now).unwrap().pop().unwrap();
    assert_eq!(head.event_id, "outbox-1");
    let generation = delivery::begin_delivery_tx(&mut tx, &head, now, now)
        .unwrap()
        .unwrap();
    delivery::fence_stale_delivering_tx(&mut tx, now + Duration::seconds(1)).unwrap();
    assert!(
        delivery::list_pending_tx(&tx, now + Duration::seconds(2))
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        delivery::list_uncertain_tx(&tx).unwrap()[0].event_id,
        head.event_id
    );
    assert!(!delivery::reconcile_uncertain_tx(&mut tx, head.seq, false).unwrap());
    assert!(
        delivery::list_pending_tx(&tx, now + Duration::seconds(2))
            .unwrap()
            .is_empty()
    );
    assert!(
        delivery::reconcile_delivery_tx(&mut tx, &head.event_id, generation + 1, "$receipt")
            .is_err()
    );
    assert!(
        delivery::complete_delivery_with_receipt_tx(&mut tx, head.seq, generation, "$receipt")
            .is_err()
    );
    delivery::reconcile_delivery_tx(&mut tx, &head.event_id, generation, "$receipt").unwrap();
    assert!(delivery::list_uncertain_tx(&tx).unwrap().is_empty());
}

#[test]
fn principal_metadata_and_mapping_are_conflict_checked() {
    let mut conn = Connection::open_in_memory().unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = Tx::new(&transaction);
    store::init_schema_tx(&mut tx).unwrap();
    let now = Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).single().unwrap();
    let recipient = Recipient {
        account_id: "account".into(),
        actor_id: "actor".into(),
        room_id: "room".into(),
        thread_id: "thread".into(),
    };
    assert!(
        transport_store::ingest_principal_request_tx(
            &mut tx, "task", &recipient, "work", "event", b"body", now
        )
        .unwrap()
    );
    assert!(
        !transport_store::ingest_principal_request_tx(
            &mut tx, "task", &recipient, "work", "event", b"body", now
        )
        .unwrap()
    );
    assert!(
        transport_store::ingest_principal_request_tx(
            &mut tx, "task", &recipient, "cancel", "event", b"body", now
        )
        .is_err()
    );
    store::claim_tx(&mut tx, "task", 0, "owner", 1, now).unwrap();
    let heads = delivery::list_pending_tx(&tx, now).unwrap();
    assert_eq!(heads[0].room_id.as_deref(), Some("room"));
    let operations: Vec<String> = {
        let mut stmt = tx
            .connection()
            .prepare("SELECT operation FROM specialist_outbox ORDER BY seq")
            .unwrap();
        stmt.query_map([], |r| r.get(0))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap()
    };
    assert_eq!(operations, vec!["queued", "ownership", "ownership"]);
    assert!(
        heads
            .iter()
            .any(|head| head.destination == "tracker" && head.operation == "ownership")
    );
    transport_store::map_tracker_task_tx(&mut tx, "task", "remote").unwrap();
    transport_store::map_tracker_task_tx(&mut tx, "task", "remote").unwrap();
    assert!(transport_store::map_tracker_task_tx(&mut tx, "task", "different").is_err());
    assert!(transport_store::map_tracker_task_tx(&mut tx, "other", "remote").is_err());
}

#[test]
fn dispatch_reconciliation_is_terminal_and_versioned() {
    let mut conn = Connection::open_in_memory().unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = Tx::new(&transaction);
    store::init_schema_tx(&mut tx).unwrap();
    let now = Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).single().unwrap();
    let recipient = Recipient {
        account_id: "account".into(),
        actor_id: "actor".into(),
        room_id: "room".into(),
        thread_id: String::new(),
    };
    transport_store::ingest_principal_request_tx(
        &mut tx, "task", &recipient, "work", "event", b"body", now,
    )
    .unwrap();
    tx.connection().execute("INSERT INTO specialist_dispatches(dispatch_id,task_id,child_session_id,state,launch_phase) VALUES('request','task','child','recovery_required',3)", []).unwrap();
    assert!(
        transport_store::reconcile_dispatch_tx(
            &mut tx,
            "task",
            "request",
            1,
            "confirmed_no_effect",
            "proof"
        )
        .is_err()
    );
    transport_store::reconcile_dispatch_tx(
        &mut tx,
        "task",
        "request",
        0,
        "confirmed_no_effect",
        "proof",
    )
    .unwrap();
    transport_store::reconcile_dispatch_tx(
        &mut tx,
        "task",
        "request",
        0,
        "confirmed_no_effect",
        "proof",
    )
    .unwrap();
    assert!(
        transport_store::reconcile_dispatch_tx(
            &mut tx,
            "task",
            "request",
            0,
            "terminal_failure",
            "proof"
        )
        .is_err()
    );
    let result: (String,i64,String) = tx.connection().query_row("SELECT t.state,t.version,d.state FROM specialist_tasks t JOIN specialist_dispatches d ON d.task_id=t.task_id", [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).unwrap();
    assert_eq!(result, ("failed".into(), 1, "completed".into()));
}
