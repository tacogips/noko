mod test_db;
use chrono::{Duration, TimeZone, Utc};
use noko_specialist::monitor::{
    MonitorDecision, ObservationFreshness, classify_observation, decide_monitor_poll,
};
use test_db::TestDb;

#[test]
fn token_and_binding_precede_cancellation() {
    for cancel in [false, true] {
        for bound in [false, true] {
            assert_eq!(
                decide_monitor_poll(cancel, false, bound),
                MonitorDecision::Reject
            );
        }
        assert_eq!(
            decide_monitor_poll(cancel, true, false),
            MonitorDecision::AwaitingBinding
        );
    }
    assert_eq!(
        decide_monitor_poll(true, true, true),
        MonitorDecision::Cancel
    );
    assert_eq!(
        decide_monitor_poll(false, true, true),
        MonitorDecision::Proceed
    );
}

#[test]
fn observation_freshness_boundary() {
    let now = Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).single().unwrap();
    assert_eq!(
        classify_observation(None, now),
        ObservationFreshness::Unavailable
    );
    assert_eq!(
        classify_observation(Some(now + Duration::seconds(1)), now),
        ObservationFreshness::Unavailable
    );
    assert_eq!(
        classify_observation(Some(now - Duration::seconds(300)), now),
        ObservationFreshness::Fresh
    );
    assert_eq!(
        classify_observation(Some(now - Duration::seconds(301)), now),
        ObservationFreshness::Stale
    );
}

#[test]
fn rejected_and_unbound_polls_do_not_mutate_heartbeat() {
    use noko_specialist::monitor::{create_monitor_tx, init_monitor_schema_tx, poll_monitor_tx};
    let mut conn = TestDb::open_in_memory().unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = noko_store_sqlite::Tx::new(&transaction);
    init_monitor_schema_tx(&mut tx).unwrap();
    tx.connection().execute_batch("CREATE TABLE specialist_dispatches(dispatch_id TEXT PRIMARY KEY, task_id TEXT NOT NULL, launch_phase INTEGER NOT NULL); CREATE TABLE specialist_tasks(task_id TEXT PRIMARY KEY, state TEXT NOT NULL); INSERT INTO specialist_tasks VALUES('task','cancel_requested'); INSERT INTO specialist_dispatches VALUES('dispatch','task',0);").unwrap();
    create_monitor_tx(&mut tx, "dispatch", b"test-control").unwrap();
    let now = Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).single().unwrap();

    assert_eq!(
        poll_monitor_tx(&mut tx, "dispatch", b"wrong", now).unwrap(),
        MonitorDecision::Reject
    );
    assert_eq!(
        poll_monitor_tx(&mut tx, "dispatch", b"test-control", now).unwrap(),
        MonitorDecision::AwaitingBinding
    );
    let heartbeat: Option<String> = tx
        .connection()
        .query_row(
            "SELECT heartbeat_at FROM specialist_monitors WHERE dispatch_id='dispatch'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(heartbeat, None);
    tx.connection()
        .execute(
            "UPDATE specialist_dispatches SET launch_phase=2 WHERE dispatch_id='dispatch'",
            [],
        )
        .unwrap();
    assert_eq!(
        poll_monitor_tx(&mut tx, "dispatch", b"test-control", now).unwrap(),
        MonitorDecision::Cancel
    );
}
