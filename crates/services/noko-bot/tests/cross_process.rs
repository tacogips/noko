use noko_bot::{
    activity::{ActivityKind, ActivityQuery, SqliteActivityStore},
    ids::{BotId, RequestId},
    jobs::{JobKind, SqliteJobLedger},
    requests::{RequestError, RequestKind, RequestStatus, SqliteRequestStore},
};
use std::{
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::Arc,
    time::{Duration, Instant},
};

const MARKER: &str = "NOKO_B7_CHILD";
fn db(path: &Path) -> noko_sqlitex::Database {
    noko_bot::schema::open(path, &noko_clock::SystemClock).unwrap()
}
fn wait_file(path: &Path) {
    let deadline = Instant::now() + Duration::from_secs(20);
    while !path.exists() {
        assert!(
            Instant::now() < deadline,
            "timed out waiting for {}",
            path.display()
        );
        std::thread::sleep(Duration::from_millis(10));
    }
}
// Ensure test failure cannot leave a child process behind.
struct OwnedChild(Child);
impl Drop for OwnedChild {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
fn spawn(root: &Path, mode: &str, bot: BotId, request: RequestId, worker: &str) -> OwnedChild {
    OwnedChild(
        Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "child_process", "--nocapture"])
            .env(MARKER, mode)
            .env("NOKO_B7_ROOT", root)
            .env("NOKO_B7_BOT", bot.to_string())
            .env("NOKO_B7_REQUEST", request.to_string())
            .env("NOKO_B7_WORKER", worker)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    )
}
fn finish(child: &mut OwnedChild) {
    assert!(child.0.wait().unwrap().success());
}
fn setup() -> (tempfile::TempDir, PathBuf, BotId, RequestId) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("private");
    let path = root.join("bot.sqlite");
    drop(db(&path));
    (
        dir,
        root,
        uuid::Uuid::now_v7().try_into().unwrap(),
        uuid::Uuid::now_v7().try_into().unwrap(),
    )
}
fn run_pair(root: &Path, mode: &str, bot: BotId, request: RequestId) {
    let mut first = spawn(root, mode, bot, request, "a");
    let mut second = spawn(root, mode, bot, request, "b");
    wait_file(&root.join("ready-a"));
    wait_file(&root.join("ready-b"));
    std::fs::write(root.join("go"), "go").unwrap();
    finish(&mut first);
    finish(&mut second);
}
#[test]
fn child_process() {
    let Ok(mode) = std::env::var(MARKER) else {
        return;
    };
    let root = PathBuf::from(std::env::var_os("NOKO_B7_ROOT").unwrap());
    let bot: BotId = std::env::var("NOKO_B7_BOT").unwrap().parse().unwrap();
    let request: RequestId = std::env::var("NOKO_B7_REQUEST").unwrap().parse().unwrap();
    let worker = std::env::var("NOKO_B7_WORKER").unwrap();
    let path = root.join("bot.sqlite");
    if mode == "kill" {
        let connection = rusqlite::Connection::open(&path).unwrap();
        connection.execute_batch("PRAGMA cache_size=10; BEGIN IMMEDIATE; INSERT INTO activity_sequences(bot_id,seq) VALUES ('uncommitted',99); CREATE TABLE crash_payload (data BLOB); INSERT INTO crash_payload VALUES (zeroblob(4194304));").unwrap();
        std::fs::write(root.join("transaction-open"), "ready").unwrap();
        loop {
            std::thread::sleep(Duration::from_secs(1));
        }
    }
    // Open before the barrier so operations contend on separate connections.
    let database = db(&path);
    std::fs::write(root.join(format!("ready-{worker}")), "ready").unwrap();
    wait_file(&root.join("go"));
    match mode.as_str() {
        "journal" => {
            let journal = SqliteActivityStore::new(
                database,
                Arc::new(noko_clock::SystemClock),
                noko_redact::Redactor::new(),
            );
            for _ in 0..40 {
                journal
                    .append(
                        bot,
                        0_u64.try_into().unwrap(),
                        ActivityKind::UserMessage,
                        &worker,
                    )
                    .unwrap();
            }
        }
        "request" => {
            let mut store = SqliteRequestStore::new(database);
            let result = store.resolve(request, "allow", &worker, 1);
            let value = match result {
                Ok(()) => "won",
                Err(RequestError::NotPending) => "lost",
                other => panic!("unexpected: {other:?}"),
            };
            std::fs::write(root.join(format!("result-{worker}")), value).unwrap();
        }
        "job" => {
            let ledger = SqliteJobLedger::new(database);
            let won = ledger
                .record_and_check(bot, JobKind::Upkeep, "period")
                .unwrap();
            std::fs::write(
                root.join(format!("result-{worker}")),
                if won { "won" } else { "lost" },
            )
            .unwrap();
        }
        _ => panic!("unknown child mode"),
    }
}
fn assert_one_winner(root: &Path) {
    let a = std::fs::read_to_string(root.join("result-a")).unwrap();
    let b = std::fs::read_to_string(root.join("result-b")).unwrap();
    assert!(matches!(
        (a.as_str(), b.as_str()),
        ("won", "lost") | ("lost", "won")
    ));
}
#[test]
fn cross_process_journal_sequences_unique() {
    let (_dir, root, bot, request) = setup();
    run_pair(&root, "journal", bot, request);
    let journal = SqliteActivityStore::new(
        db(&root.join("bot.sqlite")),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let events = journal
        .read(ActivityQuery {
            bot_id: bot,
            after_sequence: 0,
            limit: Some(100),
            wait_ms: 0,
        })
        .unwrap();
    let sequences: Vec<i64> = events.iter().map(|event| event.seq.into()).collect();
    assert_eq!(sequences, (1..=80).collect::<Vec<_>>());
}
#[test]
fn cross_process_request_resolves_once() {
    let (_dir, root, bot, request) = setup();
    let mut store = SqliteRequestStore::new(db(&root.join("bot.sqlite")));
    store
        .open(
            request,
            bot,
            RequestKind::Permission {
                action_summary: "action".into(),
                options: vec!["allow".into()],
            },
            100,
        )
        .unwrap();
    run_pair(&root, "request", bot, request);
    assert_one_winner(&root);
    assert!(matches!(
        store.get(request).unwrap().unwrap().status,
        RequestStatus::Resolved { .. }
    ));
}
#[test]
fn cross_process_job_runs_once() {
    let (_dir, root, bot, request) = setup();
    run_pair(&root, "job", bot, request);
    assert_one_winner(&root);
    let ledger = SqliteJobLedger::new(db(&root.join("bot.sqlite")));
    assert!(
        !ledger
            .record_and_check(bot, JobKind::Upkeep, "period")
            .unwrap()
    );
}
#[test]
fn killed_writer_leaves_consistent_db() {
    let (_dir, root, bot, request) = setup();
    let mut child = spawn(&root, "kill", bot, request, "a");
    wait_file(&root.join("transaction-open"));
    assert!(
        std::fs::metadata(root.join("bot.sqlite-wal"))
            .unwrap()
            .len()
            > 32
    );
    // Child::kill uses SIGKILL on Unix.
    child.0.kill().unwrap();
    assert!(!child.0.wait().unwrap().success());
    let database = db(&root.join("bot.sqlite"));
    let integrity: String = database
        .connection()
        .query_row("PRAGMA integrity_check", [], |r| r.get(0))
        .unwrap();
    assert_eq!(integrity, "ok");
    let count: i64 = database
        .connection()
        .query_row(
            "SELECT count(*) FROM activity_sequences WHERE bot_id='uncommitted'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 0);
    database
        .connection()
        .execute(
            "INSERT INTO activity_sequences(bot_id,seq) VALUES ('fresh-writer',1)",
            [],
        )
        .unwrap();
    let committed: i64 = database
        .connection()
        .query_row(
            "SELECT seq FROM activity_sequences WHERE bot_id='fresh-writer'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(committed, 1);
}
