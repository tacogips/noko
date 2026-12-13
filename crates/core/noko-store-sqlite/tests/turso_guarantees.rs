//! Session-store guarantees on the Turso engine (D41 §6): crash recovery,
//! multi-process contention, read-only inspection, and compaction.
#![cfg(unix)]
use noko_sqlitex::turso::{Database, OpenMode, SqliteOptions, TransactionBehavior, params};
use noko_store_sqlite::{compact, schema};
use std::{
    collections::BTreeSet,
    io::{BufRead, BufReader, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, ChildStdin, ChildStdout, Command, Stdio},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

const MODE: &str = "NOKO_STORE_GUARANTEE_MODE";
const ROOT: &str = "NOKO_STORE_GUARANTEE_ROOT";
const DB: &str = "runtime-message-log.sqlite";
const PROBE: &str =
    "CREATE TABLE IF NOT EXISTS guarantee_probe(id INTEGER PRIMARY KEY, v TEXT NOT NULL)";

/// Child-process entry point; a no-op unless a parent test spawned it.
#[test]
fn guarantee_child() {
    let (Some(mode), Some(root)) = (std::env::var_os(MODE), std::env::var_os(ROOT)) else {
        return;
    };
    let root = PathBuf::from(root);
    let db = schema::open(&root).unwrap();
    let conn = db.connection();
    let say = |line: &str| {
        let mut out = std::io::stdout().lock();
        writeln!(out, "{line}").unwrap();
        out.flush().unwrap();
    };
    let mut command = String::new();
    match mode.to_str().unwrap() {
        "commit_then_abort" => {
            for id in 1..=5 {
                conn.execute(
                    "INSERT INTO guarantee_probe(id, v) VALUES (?1, 'committed')",
                    params![id],
                )
                .unwrap();
            }
            conn.execute_batch(
                "BEGIN IMMEDIATE; INSERT INTO guarantee_probe(id, v) VALUES (99, 'torn');",
            )
            .unwrap();
            std::process::abort();
        }
        "hold_write_lock" => {
            conn.execute_batch(
                "BEGIN IMMEDIATE; INSERT INTO guarantee_probe(id, v) VALUES (1, 'child');",
            )
            .unwrap();
            say("READY");
            std::io::stdin().read_line(&mut command).unwrap();
            conn.execute_batch("COMMIT").unwrap();
            say("DONE");
        }
        "live_writer" => {
            for id in 1..=3 {
                conn.execute(
                    "INSERT INTO guarantee_probe(id, v) VALUES (?1, 'live')",
                    params![id],
                )
                .unwrap();
            }
            say("READY");
            std::io::stdin().read_line(&mut command).unwrap();
            if command.trim() == "abort" {
                std::process::abort();
            }
        }
        other => panic!("unknown child mode {other}"),
    }
}

struct Peer {
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: BufReader<ChildStdout>,
}

impl Peer {
    fn spawn(mode: &str, root: &Path) -> Self {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "guarantee_child",
                "--nocapture",
                "--test-threads=1",
            ])
            .env(MODE, mode)
            .env(ROOT, root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let stdin = child.stdin.take();
        let stdout = BufReader::new(child.stdout.take().unwrap());
        Self {
            child,
            stdin,
            stdout,
        }
    }

    fn wait_for(&mut self, marker: &str) {
        let mut line = String::new();
        loop {
            line.clear();
            assert_ne!(self.stdout.read_line(&mut line).unwrap(), 0, "child exited");
            // libtest prints "test guarantee_child ... " before the child output.
            if line.trim().ends_with(marker) {
                return;
            }
        }
    }

    fn send(&mut self, line: &str) {
        let stdin = self.stdin.as_mut().unwrap();
        writeln!(stdin, "{line}").unwrap();
        stdin.flush().unwrap();
    }

    fn finish(mut self) -> std::process::ExitStatus {
        drop(self.stdin.take());
        self.child.wait().unwrap()
    }
}

fn private_root() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let db = schema::open(&root).unwrap();
    db.connection().execute_batch(PROBE).unwrap();
    drop(db);
    (dir, root)
}

fn count(conn: &noko_sqlitex::turso::Connection, filter: &str) -> i64 {
    conn.query_row(
        &format!("SELECT count(*) FROM guarantee_probe WHERE {filter}"),
        (),
        |row| row.get(0),
    )
    .unwrap()
}

fn listing(root: &Path) -> BTreeSet<String> {
    std::fs::read_dir(root)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect()
}

fn staging_entries() -> BTreeSet<String> {
    std::fs::read_dir(std::env::temp_dir())
        .map(|entries| {
            entries
                .filter_map(Result::ok)
                .map(|entry| entry.file_name().to_string_lossy().into_owned())
                .filter(|name| name.starts_with("noko-schema"))
                .collect()
        })
        .unwrap_or_default()
}

fn file_len(path: &Path) -> u64 {
    std::fs::metadata(path).map_or(0, |meta| meta.len())
}

#[test]
fn aborted_writer_keeps_committed_wal_rows_and_drops_torn_transaction() {
    let (_dir, root) = private_root();
    let status = Peer::spawn("commit_then_abort", &root).finish();
    assert!(!status.success(), "child must abort");
    let path = root.join(DB);
    assert!(
        file_len(&compact::wal_path(&path)) > 0,
        "commits stay in the WAL"
    );
    let db = schema::open(&root).unwrap();
    assert_eq!(count(db.connection(), "v = 'committed'"), 5);
    assert_eq!(count(db.connection(), "id = 99"), 0);
    let integrity: String = db
        .connection()
        .query_row("PRAGMA integrity_check", (), |row| row.get(0))
        .unwrap();
    assert_eq!(integrity, "ok");
}

#[test]
fn concurrent_immediate_writers_fail_fast_or_wait_by_busy_timeout() {
    let (_dir, root) = private_root();
    let path = root.join(DB);
    let mut peer = Peer::spawn("hold_write_lock", &root);
    peer.wait_for("READY");
    let open = |wait_for_locks: bool, busy_timeout: Duration| {
        Database::open(
            &path,
            OpenMode::ReadWriteExisting,
            &SqliteOptions {
                wait_for_locks,
                busy_timeout,
                ..SqliteOptions::default()
            },
            CancellationToken::new(),
        )
        .unwrap()
    };

    let mut fail_fast = open(false, Duration::ZERO);
    let error = fail_fast
        .connection_mut()
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .err()
        .expect("a held write lock must refuse a non-waiting writer");
    assert!(error.is_busy(), "{error:?}");
    drop(fail_fast);

    let mut waiting = open(true, Duration::from_secs(5));
    let releaser = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(300));
        peer.send("commit");
        peer.wait_for("DONE");
        peer.finish()
    });
    let tx = waiting
        .connection_mut()
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    tx.execute(
        "INSERT INTO guarantee_probe(id, v) VALUES (2, 'parent')",
        (),
    )
    .unwrap();
    tx.commit().unwrap();
    assert!(releaser.join().unwrap().success());
    assert_eq!(count(waiting.connection(), "1 = 1"), 2);
}

#[test]
fn read_only_inspection_of_live_wal_store_writes_nothing() {
    let (_dir, root) = private_root();
    let path = root.join(DB);
    let wal = compact::wal_path(&path);
    let mut peer = Peer::spawn("live_writer", &root);
    peer.wait_for("READY");
    assert!(file_len(&wal) > 0);
    let main_before = std::fs::read(&path).unwrap();
    let wal_before = std::fs::read(&wal).unwrap();
    let names_before = listing(&root);
    let staging_before = staging_entries();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o500)).unwrap();

    let reader = schema::open_strict_read_only(&root).unwrap();
    assert_eq!(count(reader.connection(), "v = 'live'"), 3);
    assert_eq!(staging_entries(), staging_before);
    assert_eq!(listing(&root), names_before);
    assert_eq!(std::fs::read(&path).unwrap(), main_before);
    assert_eq!(std::fs::read(&wal).unwrap(), wal_before);

    peer.send("abort");
    assert!(!peer.finish().success());
    drop(reader);
    let reader = schema::open_strict_read_only(&root).unwrap();
    assert_eq!(count(reader.connection(), "v = 'live'"), 3);
    drop(reader);
    assert_eq!(staging_entries(), staging_before);
    assert_eq!(listing(&root), names_before);
    assert_eq!(std::fs::read(&path).unwrap(), main_before);
    assert_eq!(std::fs::read(&wal).unwrap(), wal_before);
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
}

#[test]
fn exclusive_vacuum_shrinks_and_refuses_live_peers() {
    let (_dir, root) = private_root();
    let path = root.join(DB);
    let db = schema::open(&root).unwrap();
    let conn = db.connection();
    conn.execute(
        "INSERT INTO guarantee_probe(id, v) VALUES (1, ?1)",
        params!["x".repeat(2 * 1024 * 1024)],
    )
    .unwrap();
    compact::checkpoint_truncate(conn, &path).unwrap();
    conn.execute_batch("DELETE FROM guarantee_probe").unwrap();
    compact::checkpoint_truncate(conn, &path).unwrap();

    let in_process = compact::vacuum(&path, true).unwrap_err();
    assert!(in_process.contains("database is in use"), "{in_process}");
    drop(db);

    let mut peer = Peer::spawn("live_writer", &root);
    peer.wait_for("READY");
    let cross_process = compact::vacuum(&path, true).unwrap_err();
    assert!(
        cross_process.contains("database is in use"),
        "{cross_process}"
    );
    peer.send("exit");
    assert!(peer.finish().success());

    let before = file_len(&path);
    compact::vacuum(&path, false).unwrap();
    assert!(file_len(&path) < before, "{} !< {before}", file_len(&path));
    assert_eq!(file_len(&compact::wal_path(&path)), 0);
}
