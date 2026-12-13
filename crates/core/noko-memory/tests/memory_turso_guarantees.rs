//! `memory_store_crash_and_mp_contention`: multi-process write exclusion, crash
//! recovery of an aborted writer, and non-mutating read-only inspection.
mod support;

use noko_clock::SystemClock;
use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore};
use noko_sqlitex::turso::{Database, OpenMode, SqliteOptions};
use serde_json::json;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;

const ROLE: &str = "NOKO_MEMORY_TURSO_CHILD_ROLE";
const ROOT: &str = "NOKO_MEMORY_TURSO_CHILD_ROOT";
const CHILD: &str = "memory_store_crash_and_mp_contention_child";

fn entry(value: &str) -> MemoryEntry {
    MemoryEntry {
        workflow_id: "workflow".into(),
        data: json!(value),
    }
}

fn id() -> MemoryId {
    MemoryId::new("shared").unwrap()
}

fn private_root() -> (tempfile::TempDir, PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    (temp, root)
}

fn child(role: &str, root: &Path) -> Command {
    let mut command = Command::new(std::env::current_exe().unwrap());
    command
        .args(["--exact", CHILD, "--nocapture"])
        .env(ROLE, role)
        .env(ROOT, root);
    command
}

fn digest(path: &Path) -> Option<Vec<u8>> {
    std::fs::read(path).ok().map(|bytes| {
        ring::digest::digest(&ring::digest::SHA256, &bytes)
            .as_ref()
            .to_vec()
    })
}

fn sidecar(path: &Path, suffix: &str) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(suffix);
    PathBuf::from(name)
}

/// Re-executed child process roles.
#[test]
fn memory_store_crash_and_mp_contention_child() {
    let (Ok(role), Some(root)) = (std::env::var(ROLE), std::env::var_os(ROOT)) else {
        return;
    };
    let root = PathBuf::from(root);
    let store = MemoryStore::new(&root, &SystemClock);
    match role.as_str() {
        "contend" => {
            let started = Instant::now();
            store.save(&id(), &entry("child")).unwrap();
            println!("waited_ms={}", started.elapsed().as_millis());
        }
        "abort" => {
            store.save(&id(), &entry("committed")).unwrap();
            let db = support::raw(&root.join("shared.sqlite"));
            db.execute_batch(
                "BEGIN IMMEDIATE; INSERT INTO memory_entries(workflow_id,data) VALUES('workflow','\"uncommitted\"');",
            )
            .unwrap();
            std::process::abort();
        }
        "inspect" => {
            let ids = store.list_memory_ids().unwrap();
            assert_eq!(ids, vec![id()]);
            let opts = SqliteOptions {
                require_jsonb: false,
                enable_foreign_keys: false,
                ..SqliteOptions::read_only_default()
            };
            let db = Database::open(
                &root.join("shared.sqlite"),
                OpenMode::StrictReadOnly,
                &opts,
                CancellationToken::new(),
            )
            .unwrap();
            let rows: i64 = db
                .connection()
                .query_row("SELECT count(*) FROM memory_entries", (), |r| r.get(0))
                .unwrap();
            println!("rows={rows}");
        }
        other => panic!("unknown role {other}"),
    }
}

#[test]
fn memory_store_crash_and_mp_contention_writer_waits_for_foreign_lock() {
    const HOLD: Duration = Duration::from_millis(600);
    let (_temp, root) = private_root();
    let store = MemoryStore::new(&root, &SystemClock);
    store.save(&id(), &entry("parent")).unwrap();
    let holder = support::raw(&root.join("shared.sqlite"));
    holder.execute_batch("BEGIN IMMEDIATE").unwrap();
    let running = child("contend", &root)
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    std::thread::sleep(HOLD);
    holder.execute_batch("ROLLBACK").unwrap();
    let output = running.wait_with_output().unwrap();
    assert!(output.status.success(), "contending writer failed");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let waited: u128 = stdout
        .lines()
        .find_map(|line| line.strip_prefix("waited_ms="))
        .expect("child reports its wait")
        .parse()
        .unwrap();
    assert!(
        waited >= HOLD.as_millis() / 2,
        "writer must block while another process holds the write lock ({waited} ms)"
    );
    drop(holder);
    let values: Vec<_> = store
        .load_all_workflows(&id())
        .unwrap()
        .into_iter()
        .map(|e| e.data)
        .collect();
    assert_eq!(values, vec![json!("parent"), json!("child")]);
}

#[test]
fn memory_store_crash_and_mp_contention_recovers_aborted_writer() {
    let (_temp, root) = private_root();
    let status = child("abort", &root).status().unwrap();
    assert!(!status.success(), "child must abort");
    let path = root.join("shared.sqlite");
    let wal = std::fs::metadata(sidecar(&path, "-wal"))
        .map(|m| m.len())
        .unwrap_or(0);
    assert!(
        wal > 0,
        "the aborted writer must leave an uncheckpointed WAL"
    );
    let store = MemoryStore::new(&root, &SystemClock);
    assert_eq!(
        store.load_all_workflows(&id()).unwrap(),
        vec![entry("committed")]
    );
    store.save(&id(), &entry("after")).unwrap();
    assert_eq!(
        store.load_all_workflows(&id()).unwrap(),
        vec![entry("committed"), entry("after")]
    );
}

#[test]
fn memory_store_crash_and_mp_contention_read_only_inspection_mutates_nothing() {
    let (_temp, root) = private_root();
    let store = MemoryStore::new(&root, &SystemClock);
    store.save(&id(), &entry("one")).unwrap();
    store.save(&id(), &entry("two")).unwrap();
    // Leave committed frames in the WAL by crashing a writer after its commit.
    let status = child("abort", &root).status().unwrap();
    assert!(!status.success());
    let path = root.join("shared.sqlite");
    let tshm = sidecar(&path, "-tshm");
    let had_tshm = tshm.exists();
    let tshm_before = digest(&tshm);
    let before = (digest(&path), digest(&sidecar(&path, "-wal")));
    assert!(before.0.is_some() && before.1.is_some());
    let staging = tempfile::tempdir_in(&root).unwrap();
    let output = child("inspect", &root)
        .env("TMPDIR", staging.path())
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "inspection failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("rows=3"));
    assert_eq!((digest(&path), digest(&sidecar(&path, "-wal"))), before);
    assert_eq!(tshm.exists(), had_tshm, "inspection must not create -tshm");
    assert_eq!(digest(&tshm), tshm_before);
    assert!(!sidecar(&path, "-shm").exists());
    assert_eq!(
        std::fs::read_dir(staging.path()).unwrap().count(),
        0,
        "inspection must not stage files on disk"
    );
}
