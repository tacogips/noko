use chrono::{Duration, TimeZone, Utc};
use noko_specialist::{delivery, lease};
use noko_store_sqlite::Tx;
use rusqlite::Connection;

#[test]
fn outbox_head_is_fenced_until_uncertainty_reconciled() {
    let mut conn = Connection::open_in_memory().unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = Tx::new(&transaction);
    delivery::init_outbox_schema_tx(&mut tx).unwrap();
    let now = Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).single().unwrap();
    let first = delivery::enqueue_tx(&mut tx, "task", "dest", "one", now).unwrap();
    let second = delivery::enqueue_tx(&mut tx, "task", "dest", "two", now).unwrap();
    let other = delivery::enqueue_tx(&mut tx, "task", "other", "other", now).unwrap();
    let head = delivery::select_outbox_head_tx(&tx, "task", "dest", now)
        .unwrap()
        .unwrap();
    assert_eq!(head.seq, first);
    let generation = delivery::begin_delivery_tx(&mut tx, &head, now, now)
        .unwrap()
        .unwrap();
    assert!(matches!(
        delivery::complete_delivery_tx(&mut tx, first, generation + 1),
        Err(noko_specialist::store::SpecialistError::DeliveryFence)
    ));
    assert!(
        delivery::select_outbox_head_tx(&tx, "task", "dest", now)
            .unwrap()
            .is_none()
    );
    assert_eq!(
        delivery::select_outbox_head_tx(&tx, "task", "other", now)
            .unwrap()
            .unwrap()
            .seq,
        other
    );
    delivery::fence_stale_delivering_tx(&mut tx, now + Duration::seconds(1)).unwrap();
    assert!(
        delivery::select_outbox_head_tx(&tx, "task", "dest", now + Duration::seconds(2))
            .unwrap()
            .is_none()
    );
    assert!(matches!(
        delivery::complete_delivery_tx(&mut tx, first, generation),
        Err(noko_specialist::store::SpecialistError::DeliveryFence)
    ));
    assert!(delivery::reconcile_uncertain_tx(&mut tx, first, true).unwrap());
    assert_eq!(
        delivery::select_outbox_head_tx(&tx, "task", "dest", now)
            .unwrap()
            .unwrap()
            .seq,
        second
    );
}

#[test]
fn lease_takeover_and_stale_operations_are_fenced() {
    let mut conn = Connection::open_in_memory().unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = Tx::new(&transaction);
    lease::init_lease_schema_tx(&mut tx).unwrap();
    let now = Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).single().unwrap();
    let stale = now + Duration::seconds(10);
    let a = lease::acquire_lease_tx(&mut tx, "service", "a", now, stale)
        .unwrap()
        .unwrap();
    assert!(
        lease::acquire_lease_tx(&mut tx, "service", "b", stale, stale)
            .unwrap()
            .is_none()
    );
    let b = lease::acquire_lease_tx(
        &mut tx,
        "service",
        "b",
        stale + Duration::seconds(1),
        stale + Duration::seconds(20),
    )
    .unwrap()
    .unwrap();
    assert_eq!(b.generation, a.generation + 1);
    assert!(!lease::renew_lease_tx(&mut tx, "service", "a", a.generation, stale).unwrap());
    assert!(!lease::release_lease_tx(&mut tx, "service", "a", a.generation).unwrap());
    assert!(lease::release_lease_tx(&mut tx, "service", "b", b.generation).unwrap());
}

#[test]
fn retry_bounds_and_completion_fence() {
    let mut conn = Connection::open_in_memory().unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = Tx::new(&transaction);
    delivery::init_outbox_schema_tx(&mut tx).unwrap();
    let now = Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).single().unwrap();
    let seq = delivery::enqueue_tx(&mut tx, "task", "dest", "payload", now).unwrap();
    let head = delivery::select_outbox_head_tx(&tx, "task", "dest", now)
        .unwrap()
        .unwrap();
    let generation = delivery::begin_delivery_tx(&mut tx, &head, now, now)
        .unwrap()
        .unwrap();
    assert!(delivery::fail_delivery_tx(&mut tx, seq, generation, now, Some(0)).unwrap());
    assert!(
        delivery::select_outbox_head_tx(&tx, "task", "dest", now)
            .unwrap()
            .is_none()
    );
    let retry = now + Duration::seconds(1);
    let head = delivery::select_outbox_head_tx(&tx, "task", "dest", retry)
        .unwrap()
        .unwrap();
    let generation = delivery::begin_delivery_tx(&mut tx, &head, retry, retry)
        .unwrap()
        .unwrap();
    assert!(delivery::fail_delivery_tx(&mut tx, seq, generation, retry, Some(600)).unwrap());
    assert!(
        delivery::select_outbox_head_tx(&tx, "task", "dest", retry + Duration::seconds(59))
            .unwrap()
            .is_none()
    );
    let retry2 = retry + Duration::seconds(60);
    let head = delivery::select_outbox_head_tx(&tx, "task", "dest", retry2)
        .unwrap()
        .unwrap();
    let generation = delivery::begin_delivery_tx(&mut tx, &head, retry2, retry2)
        .unwrap()
        .unwrap();
    delivery::complete_delivery_tx(&mut tx, seq, generation).unwrap();
    assert!(matches!(
        delivery::complete_delivery_tx(&mut tx, seq, generation),
        Err(noko_specialist::store::SpecialistError::DeliveryFence)
    ));
}
