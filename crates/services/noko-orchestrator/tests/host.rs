use std::sync::Arc;

use noko_bot::{
    epochs::{EpochReason, SqliteEpochStore},
    ids::BotKind,
    store::{BotStore, SqliteBotStore},
};
use noko_clock::SystemClock;
use noko_orchestrator::host::{BotHostLease, is_host_running};
use noko_redact::Redactor;

#[test]
fn host_lock_single_holder() {
    let root = tempfile::tempdir().unwrap();
    let root_path = root.path().canonicalize().unwrap();
    assert!(!is_host_running(root_path.as_path()).unwrap());
    let host = BotHostLease::try_acquire(root_path.as_path())
        .unwrap()
        .unwrap();
    assert!(is_host_running(root_path.as_path()).unwrap());
    drop(host);
    assert!(!is_host_running(root_path.as_path()).unwrap());
}

#[test]
fn probing_missing_lock_does_not_create_it() {
    let root = tempfile::tempdir().unwrap();
    std::fs::create_dir(root.path().join("bot")).unwrap();
    assert!(!is_host_running(root.path()).unwrap());
    assert!(!root.path().join("bot/host.lock").exists());
}

#[test]
fn failed_lease_insert_rolls_back_epoch_and_claim_recovery() {
    use noko_orchestrator::{
        db,
        inbox::{Inbox, InboxCommand, InboxStatus},
    };
    let root = tempfile::tempdir().unwrap();
    let root_path = root.path().canonicalize().unwrap();
    let host = BotHostLease::try_acquire(&root_path).unwrap().unwrap();
    let clock = Arc::new(SystemClock);
    let bot_path = root_path.join("bot/bot.sqlite");
    let bots = SqliteBotStore::new(
        noko_bot::schema::open(&bot_path, clock.as_ref()).unwrap(),
        clock.clone(),
    );
    let main = bots.get_by_kind(BotKind::Main).unwrap().unwrap();
    let epochs = SqliteEpochStore::new(
        noko_bot::schema::open(&bot_path, clock.as_ref()).unwrap(),
        clock.clone(),
        Redactor::new(),
    );
    let before = epochs.current(main.id).unwrap().unwrap();
    let path = root_path.join("bot/orchestrator.sqlite");
    let inbox = Inbox::new(db::open(&path, clock.as_ref()).unwrap(), clock.clone()).unwrap();
    let id = inbox
        .submit(
            "claimed",
            &InboxCommand::ResearchClose {
                thread: uuid::Uuid::now_v7().try_into().unwrap(),
            },
        )
        .unwrap();
    inbox.claim_next(host.host_id()).unwrap();
    drop(host);
    let database = db::open(&path, clock.as_ref()).unwrap();
    database.connection().execute_batch("CREATE TRIGGER reject_lease BEFORE INSERT ON bot_host_lease BEGIN SELECT RAISE(FAIL, 'injected failure'); END;").unwrap();
    assert!(BotHostLease::try_acquire(&root_path).is_err());
    assert_eq!(epochs.current(main.id).unwrap().unwrap(), before);
    assert!(matches!(
        inbox.get(id).unwrap().unwrap().status,
        InboxStatus::Claimed { .. }
    ));
}

#[test]
fn second_host_gets_none() {
    let root = tempfile::tempdir().unwrap();
    let root_path = root.path().canonicalize().unwrap();
    let host = BotHostLease::try_acquire(root_path.as_path())
        .unwrap()
        .unwrap();
    assert!(
        BotHostLease::try_acquire(root_path.as_path())
            .unwrap()
            .is_none()
    );
    drop(host);
    assert!(
        BotHostLease::try_acquire(root_path.as_path())
            .unwrap()
            .is_some()
    );
}

#[test]
fn only_main_bot_ensured_on_acquire() {
    let root = tempfile::tempdir().unwrap();
    let root_path = root.path().canonicalize().unwrap();
    let _host = BotHostLease::try_acquire(root_path.as_path())
        .unwrap()
        .unwrap();
    let clock = Arc::new(SystemClock);
    let db = noko_bot::schema::open(&root_path.as_path().join("bot/bot.sqlite"), clock.as_ref())
        .unwrap();
    let count: i64 = db
        .connection()
        .query_row("SELECT COUNT(*) FROM bots", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 1);
    let bots = SqliteBotStore::new(db, clock);
    assert!(bots.get_by_kind(BotKind::Main).unwrap().is_some());
}

#[test]
fn legacy_knowledge_bot_row_does_not_block_acquire() {
    let root = tempfile::tempdir().unwrap();
    let root_path = root.path().canonicalize().unwrap();
    let path = root_path.join("bot/bot.sqlite");
    let clock = Arc::new(SystemClock);
    let db = noko_bot::schema::open(&path, clock.as_ref()).unwrap();
    let legacy_id = uuid::Uuid::now_v7().to_string();
    db.connection().execute(
        "INSERT INTO bots(id,kind,slug,persona_name,paused,created_at) VALUES (?1,'knowledge','knowledge','knowledge',0,0)",
        [&legacy_id],
    ).unwrap();
    drop(db);
    let _host = BotHostLease::try_acquire(&root_path).unwrap().unwrap();
    let db = noko_bot::schema::open(&path, clock.as_ref()).unwrap();
    let count: i64 = db.connection().query_row(
        "SELECT COUNT(*) FROM bots WHERE id=?1 AND kind='knowledge' AND slug='knowledge' AND persona_name='knowledge' AND paused=0 AND created_at=0",
        [&legacy_id], |row| row.get(0),
    ).unwrap();
    assert_eq!(count, 1);
    let bots = SqliteBotStore::new(db, clock.clone());
    let main = bots.get_by_kind(BotKind::Main).unwrap().unwrap();
    let epochs = SqliteEpochStore::new(
        noko_bot::schema::open(&path, clock.as_ref()).unwrap(),
        clock,
        Redactor::new(),
    );
    assert!(epochs.current(main.id).unwrap().is_some());
}

#[test]
fn host_restart_rotates_epoch() {
    let root = tempfile::tempdir().unwrap();
    let root_path = root.path().canonicalize().unwrap();
    let host = BotHostLease::try_acquire(root_path.as_path())
        .unwrap()
        .unwrap();
    let path = root_path.as_path().join("bot/bot.sqlite");
    let clock = Arc::new(SystemClock);
    let bots = SqliteBotStore::new(
        noko_bot::schema::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
    );
    let main = bots.get_by_kind(BotKind::Main).unwrap().unwrap();
    let mut epochs = SqliteEpochStore::new(
        noko_bot::schema::open(&path, clock.as_ref()).unwrap(),
        clock,
        Redactor::new(),
    );
    let prior = epochs
        .rotate(main.id, EpochReason::Manual, "handover", "[\"receipt\"]")
        .unwrap();
    drop(host);
    let _host = BotHostLease::try_acquire(root_path.as_path())
        .unwrap()
        .unwrap();
    let current = epochs.current(main.id).unwrap().unwrap();
    assert_eq!(current.reason, EpochReason::HostRestart);
    assert_ne!(current.epoch, prior.epoch);
    assert_eq!(current.handover_digest, "handover");
    assert_eq!(current.active_receipts_json, "[\"receipt\"]");
}

#[tokio::test]
async fn host_dispatches_answer_to_supervisor() {
    use noko_orchestrator::{
        caps::{LaunchDigest, WorkflowOrigin},
        db,
        inbox::{Inbox, InboxCommand, InboxStatus},
        launcher::testing::ScriptedLauncher,
        monitor::DroneSupervisor,
        output_ref::OutputStore,
        state::{
            DroneRecord, DroneState, DroneStore, EscalationAnswer, EscalationKind,
            EscalationRecord, EscalationStatus, Placement,
        },
    };
    let root = tempfile::tempdir().unwrap();
    let root_path = root.path().canonicalize().unwrap();
    let host = BotHostLease::try_acquire(root_path.as_path())
        .unwrap()
        .unwrap();
    let clock = Arc::new(SystemClock);
    let dir = root_path.as_path().join("bot");
    let path = dir.join("orchestrator.sqlite");
    let store = || {
        DroneStore::new(
            db::open(&path, clock.as_ref()).unwrap(),
            clock.clone(),
            Redactor::new(),
        )
    };
    let drone = DroneRecord {
        id: uuid::Uuid::now_v7().try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        state: DroneState::FailedStalled,
        placement: Placement::Local,
        origin: WorkflowOrigin::Registered,
        launch_digest: LaunchDigest("0".repeat(64)),
        output_ref: None,
        followups: vec![],
        worktree: None,
        created_at: String::new(),
        updated_at: String::new(),
    };
    store().create(&drone).unwrap();
    let request_id: noko_orchestrator::ids::EscalationRequestId = "request-1".parse().unwrap();
    store()
        .create_escalation(&EscalationRecord {
            drone: drone.id,
            attempt: drone.attempt,
            request_id: request_id.clone(),
            kind: EscalationKind::StallExhausted,
            status: EscalationStatus::Pending,
        })
        .unwrap();
    let inbox = Inbox::new(db::open(&path, clock.as_ref()).unwrap(), clock.clone()).unwrap();
    let id = inbox
        .submit(
            "answer-test",
            &InboxCommand::Answer {
                drone: drone.id,
                request_id: request_id.clone(),
                answer: noko_orchestrator::inbox::InboxAnswer::Typed(
                    noko_orchestrator::state::EscalationAnswer::OptionId("retry".into()),
                ),
            },
        )
        .unwrap();
    // Simulate an answer queued by an older host, whose payload was a JSON string.
    let database = db::open(&path, clock.as_ref()).unwrap();
    let legacy = serde_json::json!({"Answer": {"drone": drone.id, "request_id": request_id, "answer": "retry"}});
    database
        .connection()
        .execute(
            "UPDATE inbox SET kind_json=?1 WHERE id=?2",
            rusqlite::params![legacy.to_string(), i64::from(id)],
        )
        .unwrap();
    let entry = inbox.claim_next(host.host_id()).unwrap().unwrap();
    let outputs = OutputStore::open(&dir, db::open(&path, clock.as_ref()).unwrap()).unwrap();
    let (alerts, _receiver) = tokio::sync::mpsc::channel(8);
    let supervisor = DroneSupervisor::new(
        store(),
        outputs,
        Arc::new(ScriptedLauncher::default()),
        None,
        alerts,
        clock.clone(),
    );
    assert!(
        host.dispatch_control(&inbox, &supervisor, &entry)
            .await
            .unwrap()
    );
    assert!(matches!(
        inbox.get(id).unwrap().unwrap().status,
        InboxStatus::Done { .. }
    ));
    assert_eq!(
        store()
            .get_escalation(drone.id, drone.attempt, &request_id)
            .unwrap()
            .unwrap()
            .status,
        EscalationStatus::Answered {
            answer: EscalationAnswer::OptionId("retry".into())
        }
    );
}

#[test]
fn topic_dispatch_leases_are_unique_and_share_the_host_lock() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let host = BotHostLease::try_acquire(&path).unwrap().unwrap();
    let coordinator = host.into_topic_coordinator().unwrap();
    let first = noko_tasks::TopicId::new("topic:first").unwrap();
    let second = noko_tasks::TopicId::new("topic:second").unwrap();
    let lease = coordinator.take_topic_lease(&first).unwrap();
    assert!(coordinator.take_topic_lease(&first).is_none());
    let other = coordinator.take_topic_lease(&second).unwrap();
    assert!(BotHostLease::try_acquire(&path).unwrap().is_none());
    drop(lease);
    let replacement = coordinator.take_topic_lease(&first).unwrap();
    drop(coordinator);
    drop(other);
    assert!(BotHostLease::try_acquire(&path).unwrap().is_none());
    drop(replacement);
    assert!(BotHostLease::try_acquire(&path).unwrap().is_some());
}

#[test]
fn dispatch_lease_keeps_host_locked_and_is_issued_once() {
    let root = tempfile::tempdir().unwrap();
    let mut host = BotHostLease::try_acquire(&root.path().canonicalize().unwrap())
        .unwrap()
        .unwrap();
    let dispatch = host.take_dispatch_lease().unwrap();
    assert!(host.take_dispatch_lease().is_none());
    assert!(
        BotHostLease::try_acquire(&root.path().canonicalize().unwrap())
            .unwrap()
            .is_none()
    );
    drop(host);
    let db = noko_orchestrator::db::open(
        &root
            .path()
            .canonicalize()
            .unwrap()
            .join("bot/orchestrator.sqlite"),
        &SystemClock,
    )
    .unwrap();
    let lease_count = || {
        db.connection()
            .query_row("SELECT COUNT(*) FROM bot_host_lease", [], |row| {
                row.get::<_, i64>(0)
            })
            .unwrap()
    };
    assert_eq!(lease_count(), 1);
    assert!(
        BotHostLease::try_acquire(&root.path().canonicalize().unwrap())
            .unwrap()
            .is_none()
    );
    drop(dispatch);
    assert_eq!(lease_count(), 0);
    assert!(
        BotHostLease::try_acquire(&root.path().canonicalize().unwrap())
            .unwrap()
            .is_some()
    );
}

#[test]
fn task_acceptance_survives_host_restart() {
    use noko_orchestrator::{
        ids::DroneId,
        inbox::{InboxCommand, Placement, SendInstruction},
    };
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let item = noko_tasks::WorkItemId(uuid::Uuid::now_v7());
    let drone = DroneId::try_from(uuid::Uuid::now_v7()).unwrap();
    let command = InboxCommand::Send(SendInstruction {
        text: "synthetic task".into(),
        topic: None,
        workflow_hint: None,
        after: vec![],
        placement: Placement::Local,
        detach: true,
        cwd: None,
    });
    let host = BotHostLease::try_acquire(&path).unwrap().unwrap();
    let id = host
        .accept_task_dispatch(&item, 4, drone, &command)
        .unwrap();
    assert_eq!(
        host.accept_task_dispatch(&item, 4, drone, &command)
            .unwrap(),
        id
    );
    let different_command = InboxCommand::Send(SendInstruction {
        text: "different synthetic task".into(),
        topic: None,
        workflow_hint: None,
        after: vec![],
        placement: Placement::Local,
        detach: true,
        cwd: None,
    });
    assert!(
        host.accept_task_dispatch(&item, 4, drone, &different_command)
            .is_err()
    );
    drop(host);
    let host = BotHostLease::try_acquire(&path).unwrap().unwrap();
    assert!(host.task_dispatch_accepted(&item, 4, drone).unwrap());
    assert!(!host.task_dispatch_accepted(&item, 5, drone).unwrap());
    let coordinator = host.into_topic_coordinator().unwrap();
    assert_eq!(
        coordinator
            .accept_task_dispatch(&item, 4, drone, &command)
            .unwrap(),
        id
    );
    assert!(
        coordinator
            .acceptance_reader()
            .task_dispatch_accepted(&item, 4, drone)
            .unwrap()
    );
    let changed_command = InboxCommand::Send(SendInstruction {
        text: "different synthetic task".into(),
        topic: None,
        workflow_hint: None,
        after: vec![],
        placement: Placement::Local,
        detach: true,
        cwd: None,
    });
    assert!(
        coordinator
            .accept_task_dispatch(&item, 4, drone, &changed_command)
            .is_err()
    );
    assert!(
        coordinator
            .acceptance_reader()
            .task_dispatch_accepted(&item, 4, drone)
            .unwrap()
    );
    let other = DroneId::try_from(uuid::Uuid::now_v7()).unwrap();
    assert!(
        coordinator
            .accept_task_dispatch(&item, 4, other, &command)
            .is_err()
    );
}
