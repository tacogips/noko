use noko_bot::{
    ids::BotId,
    jobs::{JobKind, LookAroundPolicy, SqliteJobLedger, catch_up_periods, validate_upkeep},
    schema,
};
use noko_clock::SystemClock;
use std::collections::HashSet;

#[test]
fn job_period_runs_once() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/bot.sqlite");
    let one = SqliteJobLedger::new(schema::open(&path, &SystemClock).unwrap());
    let two = SqliteJobLedger::new(schema::open(&path, &SystemClock).unwrap());
    let bot = BotId::try_from(uuid::Uuid::now_v7()).unwrap();
    assert!(
        one.record_and_check(bot, JobKind::Upkeep, "2026-12-01")
            .unwrap()
    );
    assert!(
        !two.record_and_check(bot, JobKind::Upkeep, "2026-12-01")
            .unwrap()
    );
    assert!(
        two.record_and_check(bot, JobKind::LookAround, "2026-12-01")
            .unwrap()
    );
}
#[test]
fn catch_up_at_most_30_oldest_first() {
    let periods: Vec<String> = (0..50).rev().map(|i| format!("{i:02}")).collect();
    let recorded = HashSet::from(["00".to_owned(), "02".to_owned()]);
    let actual = catch_up_periods(&periods, &recorded);
    assert_eq!(actual.len(), 30);
    assert_eq!(actual[0], "01");
    assert_eq!(actual[1], "03");
    assert_eq!(actual[29], "31");
}
#[test]
fn upkeep_cannot_wipe_small_memory() {
    for n in 1..=3 {
        assert!(validate_upkeep(n, n).is_err());
        assert!(validate_upkeep(n, n - 1).is_ok());
    }
}
#[test]
fn upkeep_cannot_remove_over_half() {
    for n in 4..10 {
        assert!(validate_upkeep(n, n / 2).is_ok());
        assert!(validate_upkeep(n, n / 2 + 1).is_err());
    }
}
#[test]
fn look_around_policy_read_only() {
    let p = LookAroundPolicy::default();
    assert!(p.validate().is_ok());
    let mut p = p;
    p.writable_paths.push("/tmp".into());
    assert!(p.validate().is_err());
    p.writable_paths.clear();
    p.api_keys.push("synthetic".into());
    assert!(p.validate().is_err());
    p.api_keys.clear();
    p.permission_wait_ms = 1;
    assert!(p.validate().is_err());
    p.permission_wait_ms = 0;
    p.mutating_commands = true;
    assert!(p.validate().is_err());
    p.mutating_commands = false;
    p.mutating_plugins = true;
    assert!(p.validate().is_err());
}

#[test]
fn placeholder_migration_upgrade_preserves_existing_data() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/bot.sqlite");
    {
        let db = schema::open(&path, &SystemClock).unwrap();
        db.connection()
            .execute_batch(
                "INSERT INTO bot_suggestions(id,bot_id,text,status) VALUES ('s','b','kept','open');
             DROP TABLE bot_job_runs;
             DROP TABLE bot_memory;
             DROP TABLE bot_memory_changes;
             DROP TABLE bot_memory_pending;
             PRAGMA user_version=8;",
            )
            .unwrap();
    }
    let db = schema::open(&path, &SystemClock).unwrap();
    let text: String = db
        .connection()
        .query_row("SELECT text FROM bot_suggestions WHERE id='s'", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(text, "kept");
    for table in [
        "bot_job_runs",
        "bot_memory",
        "bot_memory_changes",
        "bot_memory_pending",
    ] {
        let exists: bool = db
            .connection()
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
                [table],
                |r| r.get(0),
            )
            .unwrap();
        assert!(exists, "missing {table}");
    }
}
