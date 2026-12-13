#![cfg(unix)]
use noko_session::SessionId;
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, schema};
use std::{
    os::unix::fs::PermissionsExt,
    sync::{Arc, Barrier},
};

#[test]
fn authority_is_exclusive_fenced_and_durable() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = dir.path().canonicalize().unwrap();
    let first = SqliteStore::from_database(schema::open(&root).unwrap());
    let second = SqliteStore::from_database(schema::open(&root).unwrap());
    let id = SessionId::new("monitor-target").unwrap();
    first
        .immediate_transaction(|tx| {
            tx.connection()
                .execute(
                    "INSERT INTO workflow_runtime_snapshots VALUES (?1,?1,NULL,'{}')",
                    params![id.as_str()],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    let barrier = Arc::new(Barrier::new(2));
    let worker_barrier = barrier.clone();
    let worker_id = id.clone();
    let worker = std::thread::spawn(move || {
        worker_barrier.wait();
        second.acquire_monitor(&worker_id).unwrap()
    });
    barrier.wait();
    let a = first.acquire_monitor(&id).unwrap();
    let b = worker.join().unwrap();
    assert_ne!(a.is_some(), b.is_some());
    let epoch = a.or(b).unwrap().epoch;
    assert!(
        first
            .record_monitor_escalation(&id, epoch, "synthetic reason")
            .unwrap()
    );
    assert!(first.monitor_escalation_unchanged(&id).unwrap());
    assert!(first.increment_monitor_intervention(&id, epoch).unwrap());
    assert!(first.reserve_monitor_restart(&id, epoch, 1).unwrap());
    assert!(!first.reserve_monitor_restart(&id, epoch, 1).unwrap());
    // Simulate a dead owner; recovery is called only after acquiring its owner lock.
    assert_eq!(first.recover_monitor_authorities().unwrap(), 1);
    drop(first);
    let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
    let next = reopened.acquire_monitor(&id).unwrap().unwrap();
    assert_eq!(next.epoch, epoch + 1);
    assert_eq!((next.intervention_count, next.restart_count), (1, 1));
    assert!(!reopened.release_monitor(&id, epoch).unwrap());
    assert!(!reopened.increment_monitor_intervention(&id, epoch).unwrap());
    assert!(
        !reopened
            .record_monitor_escalation(&id, epoch, "stale")
            .unwrap()
    );
    assert!(!reopened.reserve_monitor_restart(&id, epoch, 3).unwrap());
    assert!(reopened.release_monitor(&id, next.epoch).unwrap());
    reopened.immediate_transaction(|tx| {
        tx.connection().execute("UPDATE workflow_runtime_snapshots SET header_json='changed' WHERE session_id=?1", params![id.as_str()]).unwrap();
        Ok(())
    }).unwrap();
    assert!(!reopened.monitor_escalation_unchanged(&id).unwrap());
}
