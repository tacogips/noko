use noko_clock::SystemClock;
use noko_orchestrator::{
    db,
    ids::DroneId,
    inbox::{Inbox, InboxCommand, InboxError, InboxStatus},
};
use std::{
    sync::{Arc, Barrier},
    time::Duration,
};
use uuid::Uuid;

fn open(path: &std::path::Path) -> Inbox {
    Inbox::new(db::open(path, &SystemClock).unwrap(), Arc::new(SystemClock)).unwrap()
}
fn command() -> InboxCommand {
    InboxCommand::Cancel {
        drone: DroneId::try_from(Uuid::now_v7()).unwrap(),
    }
}
#[test]
fn inbox_claim_exactly_once_across_threads() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("private/db.sqlite");
    let inbox = open(&path);
    let id = inbox.submit("once", &command()).unwrap();
    let barrier = Arc::new(Barrier::new(8));
    let handles: Vec<_> = (0..8)
        .map(|_| {
            let inbox = open(&path);
            let barrier = Arc::clone(&barrier);
            std::thread::spawn(move || {
                barrier.wait();
                inbox.claim_next(Uuid::now_v7()).unwrap()
            })
        })
        .collect();
    let claimed: Vec<_> = handles
        .into_iter()
        .filter_map(|h| h.join().unwrap())
        .collect();
    assert_eq!(claimed.len(), 1);
    assert_eq!(claimed[0].id, id);
}
#[test]
fn inbox_idempotent_submission() {
    let dir = tempfile::tempdir().unwrap();
    let inbox = open(&dir.path().canonicalize().unwrap().join("private/db.sqlite"));
    let first = command();
    let id = inbox.submit("same", &first).unwrap();
    assert_eq!(inbox.submit("same", &command()).unwrap(), id);
    assert_eq!(inbox.get(id).unwrap().unwrap().command, first);
}

#[test]
fn task_acceptance_is_atomic_idempotent_and_survives_reopen() {
    use noko_orchestrator::inbox::{Placement, SendInstruction};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("private/db.sqlite");
    let item = noko_tasks::WorkItemId(Uuid::now_v7());
    let drone = DroneId::try_from(Uuid::now_v7()).unwrap();
    let other = DroneId::try_from(Uuid::now_v7()).unwrap();
    let command = InboxCommand::Send(SendInstruction {
        text: "synthetic task".into(),
        topic: None,
        workflow_hint: None,
        after: vec![],
        placement: Placement::Local,
        detach: true,
        cwd: None,
    });
    let inbox = open(&path);
    assert!(!inbox.task_dispatch_accepted(&item, 1, drone).unwrap());
    let id = inbox
        .accept_task_dispatch(&item, 1, drone, &command)
        .unwrap();
    assert_eq!(
        inbox
            .accept_task_dispatch(&item, 1, drone, &command)
            .unwrap(),
        id
    );
    assert!(
        inbox
            .accept_task_dispatch(&item, 1, other, &command)
            .is_err()
    );
    assert!(inbox.submit("autonomous-task:fake", &command).is_err());
    drop(inbox);
    let reopened = open(&path);
    assert!(reopened.task_dispatch_accepted(&item, 1, drone).unwrap());
    assert!(reopened.task_dispatch_accepted(&item, 1, other).is_err());
    assert_eq!(reopened.drone_for_dispatch(id).unwrap(), drone);
    assert_eq!(reopened.claim_next(Uuid::now_v7()).unwrap().unwrap().id, id);
    assert!(reopened.claim_next(Uuid::now_v7()).unwrap().is_none());
}
#[test]
fn budgeted_task_acceptance_binds_reservation_across_restarts() {
    use noko_orchestrator::inbox::{Placement, SendInstruction};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("private/db.sqlite");
    let item = noko_tasks::WorkItemId(Uuid::now_v7());
    let drone = DroneId::try_from(Uuid::now_v7()).unwrap();
    let command = InboxCommand::Send(SendInstruction {
        text: "synthetic task".into(),
        topic: None,
        workflow_hint: None,
        after: vec![],
        placement: Placement::Local,
        detach: true,
        cwd: None,
    });
    let inbox = open(&path);
    assert!(
        inbox
            .accept_budgeted_task_dispatch(&item, 1, drone, &command, 0)
            .is_err()
    );
    assert!(
        inbox
            .accept_budgeted_task_dispatch(&item, 1, drone, &command, u64::MAX)
            .is_err()
    );
    let id = inbox
        .accept_budgeted_task_dispatch(&item, 1, drone, &command, 42)
        .unwrap();
    assert_eq!(
        inbox
            .accept_budgeted_task_dispatch(&item, 1, drone, &command, 42)
            .unwrap(),
        id
    );
    assert!(
        inbox
            .accept_budgeted_task_dispatch(&item, 1, drone, &command, 43)
            .is_err()
    );
    assert!(
        inbox
            .accept_task_dispatch(&item, 1, drone, &command)
            .is_err()
    );
    drop(inbox);
    let reopened = open(&path);
    assert_eq!(reopened.task_dispatch_token_limit(id).unwrap(), Some(42));
    assert!(reopened.task_dispatch_accepted(&item, 1, drone).unwrap());
}

#[test]
fn legacy_text_budget_is_migrated_without_losing_reservation() {
    use noko_orchestrator::inbox::{Placement, SendInstruction};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("private/db.sqlite");
    let item = noko_tasks::WorkItemId(Uuid::now_v7());
    let drone = DroneId::try_from(Uuid::now_v7()).unwrap();
    let command = InboxCommand::Send(SendInstruction {
        text: "synthetic task".into(),
        topic: None,
        workflow_hint: None,
        after: vec![],
        placement: Placement::Local,
        detach: true,
        cwd: None,
    });
    let inbox = open(&path);
    let id = inbox
        .accept_budgeted_task_dispatch(&item, 1, drone, &command, 42)
        .unwrap();
    drop(inbox);
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch("ALTER TABLE autonomous_dispatch_budget RENAME TO budget_new; CREATE TABLE autonomous_dispatch_budget (inbox_id INTEGER PRIMARY KEY REFERENCES inbox(id), token_limit TEXT NOT NULL); INSERT INTO autonomous_dispatch_budget SELECT inbox_id, CAST(token_limit AS TEXT) FROM budget_new; DROP TABLE budget_new; DROP TABLE direct_task_dispatch; PRAGMA user_version=13;").unwrap();
    drop(conn);
    let inbox = open(&path);
    assert_eq!(inbox.task_dispatch_token_limit(id).unwrap(), Some(42));
    assert_eq!(
        inbox
            .accept_budgeted_task_dispatch(&item, 1, drone, &command, 42)
            .unwrap(),
        id
    );
    drop(inbox);
    let conn = rusqlite::Connection::open(&path).unwrap();
    let kind: String = conn
        .query_row(
            "SELECT typeof(token_limit) FROM autonomous_dispatch_budget",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(kind, "integer");
}
#[tokio::test]
async fn await_result_times_out() {
    let dir = tempfile::tempdir().unwrap();
    let inbox = open(&dir.path().canonicalize().unwrap().join("private/db.sqlite"));
    let id = inbox.submit("wait", &command()).unwrap();
    assert!(matches!(
        inbox.await_result(id, Duration::from_millis(20)).await,
        Err(InboxError::Timeout)
    ));
}
#[test]
fn stale_claim_requeued_after_host_loss() {
    let dir = tempfile::tempdir().unwrap();
    let inbox = open(&dir.path().canonicalize().unwrap().join("private/db.sqlite"));
    let id = inbox.submit("stale", &command()).unwrap();
    let old = Uuid::now_v7();
    let new = Uuid::now_v7();
    assert_eq!(inbox.claim_next(old).unwrap().unwrap().id, id);
    assert_eq!(inbox.requeue_stale_claims(Some(new)).unwrap(), 1);
    assert_eq!(inbox.claim_next(new).unwrap().unwrap().id, id);
    assert!(matches!(
        inbox.complete(id, old, &serde_json::json!(null)),
        Err(InboxError::NotClaimed)
    ));
    inbox
        .complete(id, new, &serde_json::json!({"ok":true}))
        .unwrap();
    assert!(matches!(
        inbox.get(id).unwrap().unwrap().status,
        InboxStatus::Done { .. }
    ));
}

#[test]
fn send_allows_at_most_eight_dependencies() {
    use noko_orchestrator::inbox::{Placement, SendInstruction};
    let dir = tempfile::tempdir().unwrap();
    let inbox = open(&dir.path().canonicalize().unwrap().join("private/db.sqlite"));
    let mut send = SendInstruction {
        text: "task".into(),
        topic: None,
        workflow_hint: None,
        after: (0..8)
            .map(|_| DroneId::try_from(Uuid::now_v7()).unwrap())
            .collect(),
        placement: Placement::Auto,
        detach: false,
        cwd: None,
    };
    inbox
        .submit("eight", &InboxCommand::Send(send.clone()))
        .unwrap();
    send.after.push(DroneId::try_from(Uuid::now_v7()).unwrap());
    assert!(matches!(
        inbox.submit("nine", &InboxCommand::Send(send)),
        Err(InboxError::Invalid(_))
    ));
}
