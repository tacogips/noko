use noko_bot::{
    epochs::{EpochReason, SqliteEpochStore, should_rotate},
    ids::BotId,
};
use std::sync::Arc;

fn bot_id() -> BotId {
    uuid::Uuid::now_v7().try_into().unwrap()
}
fn store(path: &std::path::Path, redactor: noko_redact::Redactor) -> SqliteEpochStore {
    SqliteEpochStore::new(
        noko_bot::schema::open(path, &noko_clock::SystemClock).unwrap(),
        Arc::new(noko_clock::SystemClock),
        redactor,
    )
}
#[test]
fn rotate_opens_exactly_one_epoch() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("epochs.sqlite");
    let bot = bot_id();
    let mut store = store(&path, noko_redact::Redactor::new());
    let first = store.rotate(bot, EpochReason::Initial, "", "[]").unwrap();
    let second = store
        .rotate(bot, EpochReason::Manual, "handover", "[]")
        .unwrap();
    assert_eq!(u64::from(second.epoch), u64::from(first.epoch) + 1);
    assert_eq!(store.current(bot).unwrap(), Some(second));
    let db = noko_bot::schema::open(&path, &noko_clock::SystemClock).unwrap();
    let (open, closed): (i64, i64) = db.connection().query_row("SELECT count(*) FILTER (WHERE closed_at IS NULL), count(*) FILTER (WHERE closed_at IS NOT NULL) FROM bot_session_epochs WHERE bot_id=?1", [bot.to_string()], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
    assert_eq!((open, closed), (1, 1));
}
#[test]
fn rotate_threshold_75_percent() {
    assert!(!should_rotate(74, 100));
    assert!(should_rotate(75, 100));
    assert!(should_rotate(76, 100));
    assert!(!should_rotate(0, 0));
    assert!(should_rotate(u64::MAX, u64::MAX));
}
#[test]
fn handover_digest_capped_and_redacted() {
    let dir = tempfile::tempdir().unwrap();
    let mut redactor = noko_redact::Redactor::new();
    redactor.register_secret("synthetic-secret");
    let mut store = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("epochs.sqlite"),
        redactor,
    );
    let receipts = serde_json::to_string(&(0..80).collect::<Vec<_>>()).unwrap();
    let epoch = store
        .rotate(
            bot_id(),
            EpochReason::Manual,
            &format!("synthetic-secret{}", "é".repeat(9000)),
            &receipts,
        )
        .unwrap();
    assert!(!epoch.handover_digest.contains("synthetic-secret"));
    assert!(epoch.handover_digest.starts_with("[REDACTED]"));
    assert!(epoch.handover_digest.len() <= 16_384);
    assert_eq!(
        serde_json::from_str::<Vec<i32>>(&epoch.active_receipts_json)
            .unwrap()
            .len(),
        64
    );
}
