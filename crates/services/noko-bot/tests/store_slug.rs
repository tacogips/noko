use std::sync::Arc;

use noko_bot::{
    epochs::{EpochReason, SqliteEpochStore},
    ids::{BotKind, RequestId},
    requests::{RequestKind, SqliteRequestStore},
    store::{BotStore, SqliteBotStore, StoreError, normalize_slug},
};

#[test]
fn slug_normalizes_and_truncates_to_63() {
    assert_eq!(
        normalize_slug("Hello__WORLD !! hi").unwrap(),
        "hello-world-hi"
    );
    assert_eq!(normalize_slug(&"A".repeat(70)).unwrap(), "a".repeat(63));
}

#[test]
fn slug_never_empty_or_trailing_dash() {
    assert!(matches!(
        normalize_slug("--!!!--"),
        Err(StoreError::InvalidSlug)
    ));
    assert_eq!(
        normalize_slug(&format!("{}--tail", "a".repeat(62))).unwrap(),
        "a".repeat(62)
    );
}

#[test]
fn one_bot_per_kind() {
    let dir = tempfile::tempdir().unwrap();
    let db = noko_bot::schema::open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("bot.sqlite"),
        &noko_clock::SystemClock,
    )
    .unwrap();
    let store = SqliteBotStore::new(db, Arc::new(noko_clock::SystemClock));
    let first = store.ensure_bot(BotKind::Main, "one").unwrap();
    let second = store.ensure_bot(BotKind::Main, "two").unwrap();
    assert_eq!(first, second);
    assert_eq!(store.get_by_kind(BotKind::Main).unwrap(), Some(first));
}

#[test]
fn legacy_knowledge_row_is_inert() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/bot.sqlite");
    let clock = Arc::new(noko_clock::SystemClock);
    let db = noko_bot::schema::open(&path, clock.as_ref()).unwrap();
    db.connection().execute(
        "INSERT INTO bots(id,kind,slug,persona_name,paused,created_at) VALUES (?1,'knowledge','knowledge','knowledge',0,0)",
        [uuid::Uuid::now_v7().to_string()],
    ).unwrap();
    let store = SqliteBotStore::new(db, clock.clone());
    let main = store.ensure_bot(BotKind::Main, "main").unwrap();
    assert_eq!(store.get_by_kind(BotKind::Main).unwrap(), Some(main));
    let db = noko_bot::schema::open(&path, clock.as_ref()).unwrap();
    let count: i64 = db
        .connection()
        .query_row(
            "SELECT COUNT(*) FROM bots WHERE kind='knowledge'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
}

#[test]
fn delete_running_requires_force() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("bot.sqlite");
    let open = || noko_bot::schema::open(&path, &noko_clock::SystemClock).unwrap();
    let store = SqliteBotStore::new(open(), Arc::new(noko_clock::SystemClock));
    let bot = store.ensure_bot(BotKind::Main, "main").unwrap();
    let mut epochs = SqliteEpochStore::new(
        open(),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    epochs
        .rotate(bot.id, EpochReason::Initial, "", "[]")
        .unwrap();
    let mut requests = SqliteRequestStore::new(open());
    let id: RequestId = uuid::Uuid::now_v7().try_into().unwrap();
    requests
        .open(
            id,
            bot.id,
            RequestKind::Question {
                prompt: "Continue?".into(),
                options: vec!["yes".into()],
            },
            i64::MAX,
        )
        .unwrap();
    assert!(matches!(
        store.delete(bot.id, false),
        Err(StoreError::RunningSessions)
    ));
    assert!(store.get(bot.id).unwrap().is_some());
    store.delete(bot.id, true).unwrap();
    assert!(store.get(bot.id).unwrap().is_none());
}

#[test]
fn delete_tool_call_in_open_epoch_requires_force_but_closed_epoch_does_not() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/bot.sqlite");
    let open = || noko_bot::schema::open(&path, &noko_clock::SystemClock).unwrap();
    let store = SqliteBotStore::new(open(), Arc::new(noko_clock::SystemClock));
    let bot = store.ensure_bot(BotKind::Main, "main").unwrap();
    let mut epochs = SqliteEpochStore::new(
        open(),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let current = epochs
        .rotate(bot.id, EpochReason::Initial, "", "[]")
        .unwrap();
    let activity = noko_bot::activity::SqliteActivityStore::new(
        open(),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    activity
        .append(
            bot.id,
            current.epoch,
            noko_bot::activity::ActivityKind::ToolCallStarted {
                call_id: "pending".into(),
            },
            "",
        )
        .unwrap();
    assert!(matches!(
        store.delete(bot.id, false),
        Err(StoreError::RunningSessions)
    ));
    activity
        .append(
            bot.id,
            current.epoch,
            noko_bot::activity::ActivityKind::ToolCallFinished {
                call_id: "pending".into(),
                status: "success".into(),
            },
            "",
        )
        .unwrap();
    store.delete(bot.id, false).unwrap();
    assert!(store.get(bot.id).unwrap().is_none());
}

#[test]
fn delete_tool_call_in_closed_epoch_does_not_require_force() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/bot.sqlite");
    let open = || noko_bot::schema::open(&path, &noko_clock::SystemClock).unwrap();
    let store = SqliteBotStore::new(open(), Arc::new(noko_clock::SystemClock));
    let bot = store.ensure_bot(BotKind::Main, "main").unwrap();
    let mut epochs = SqliteEpochStore::new(
        open(),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let current = epochs
        .rotate(bot.id, EpochReason::Initial, "", "[]")
        .unwrap();
    let activity = noko_bot::activity::SqliteActivityStore::new(
        open(),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    activity
        .append(
            bot.id,
            current.epoch,
            noko_bot::activity::ActivityKind::ToolCallStarted {
                call_id: "pending".into(),
            },
            "",
        )
        .unwrap();
    epochs
        .rotate(bot.id, EpochReason::Manual, "", "[]")
        .unwrap();
    store.delete(bot.id, false).unwrap();
    assert!(store.get(bot.id).unwrap().is_none());
}
