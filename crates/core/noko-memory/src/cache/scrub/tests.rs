//! `cache_scrub_recovery`: the two-stage scrub survives every crash and I/O fault
//! boundary without leaking deleted payload bytes or losing live rows.
use super::Point;
use crate::cache::bound_vfs::faults;
use crate::cache::{CachePut, CacheReference, CacheStore};
use noko_sqlitex::turso::{Database, SqliteOptions};
use std::path::Path;
use std::process::Command;
use tokio_util::sync::CancellationToken;

const NOW: i64 = 1_700_000_000_000;
const SMALL: &str = "NOKO_SMALL_SECRET_SENTINEL_1234";
const LARGE_PREFIX: &str = "NOKO_LARGE_OVERFLOW_SENTINEL_";
const LIVE: &str = "KEEP_LIVE_ROW_INTACT";
const CACHE_ID: &str = "scrub";
const LEAF: &str = "scrub.cache.sqlite";
/// Marker file in the child's working directory: line 1 = cache root, line 2 = abort point.
const CHILD_MARKER: &str = "noko-cache-scrub-child.marker";

fn private_root() -> tempfile::TempDir {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    dir
}

fn entry(key: &str, payload: serde_json::Value) -> CachePut {
    CachePut {
        key: key.into(),
        fetched_at: "2023-11-14T22:13:20.000Z".into(),
        payload,
        protect_from_eviction: false,
    }
}

fn large_sentinel() -> String {
    let mut value = LARGE_PREFIX.to_owned();
    while value.len() < 12 * 1024 {
        value.push('Z');
    }
    value
}

/// Store an inline secret, a 12 KiB overflow secret, and an unrelated live row,
/// then return the references that delete both secrets.
fn seed(store: &CacheStore) -> Vec<CacheReference> {
    let stored = store
        .put(
            CACHE_ID,
            "scope",
            &[
                entry("live", serde_json::json!(LIVE)),
                entry("secret-large", serde_json::json!(large_sentinel())),
                entry("secret-small", serde_json::json!(SMALL)),
            ],
            NOW,
        )
        .unwrap();
    stored
        .results
        .iter()
        .filter(|row| row.key.starts_with("secret-"))
        .map(|row| CacheReference {
            key: row.key.clone(),
            revision: row.entry.as_ref().unwrap().revision.clone(),
        })
        .collect()
}

fn read_or_empty(path: &Path) -> Vec<u8> {
    std::fs::read(path).unwrap_or_default()
}

fn contains(haystack: &[u8], needle: &str) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle.as_bytes())
}

/// On-disk state observed without opening the cache files for writing.
struct Disk {
    pending: i64,
    wal_len: usize,
    leaked: bool,
}

fn inspect(root: &Path) -> Disk {
    let main = read_or_empty(&root.join(LEAF));
    let wal = read_or_empty(&root.join(format!("{LEAF}-wal")));
    let leaked = [&main, &wal]
        .iter()
        .any(|bytes| contains(bytes, SMALL) || contains(bytes, LARGE_PREFIX));
    let opts = SqliteOptions {
        require_jsonb: false,
        enable_foreign_keys: false,
        ..SqliteOptions::read_only_default()
    };
    let wal_len = wal.len();
    let snapshot = Database::open_memory_readonly_snapshot(
        main,
        (!wal.is_empty()).then_some(wal),
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    let pending = snapshot
        .connection()
        .query_row(
            "SELECT pending FROM cache_scrub_state WHERE id=1",
            (),
            |r| r.get(0),
        )
        .unwrap();
    Disk {
        pending,
        wal_len,
        leaked,
    }
}

/// The next admission must finish the scrub, keep the live row, and leave an
/// empty WAL with no sentinel bytes anywhere.
fn assert_recovered(root: &Path) {
    let store = CacheStore::new(root);
    assert_eq!(
        store.keys(CACHE_ID, "scope", 10).unwrap(),
        vec!["live".to_owned()]
    );
    let disk = inspect(root);
    assert_eq!(disk.pending, 0);
    assert_eq!(disk.wal_len, 0);
    assert!(!disk.leaked, "deleted payload bytes survived recovery");
    let live = store
        .get(CACHE_ID, "scope", &["live".into()], NOW, 65536, false)
        .unwrap();
    assert_eq!(
        live.results[0].entry.as_ref().unwrap().payload,
        Some(serde_json::json!(LIVE))
    );
}

/// Delete both secrets with `arm` installed as the scrub boundary hook.
fn delete_with_hook(root: &Path, arm: impl FnMut(Point) + 'static) -> bool {
    let store = CacheStore::new(root);
    let refs = seed(&store);
    super::set_hook(Some(Box::new(arm)));
    let result = store.delete(CACHE_ID, "scope", &refs, NOW);
    super::set_hook(None);
    faults::clear();
    result.is_ok()
}

fn point_name(point: Point) -> &'static str {
    match point {
        Point::AfterCommit => "after-commit",
        Point::BeforeVacuum => "before-vacuum",
        Point::BeforeCheckpoint1 => "before-checkpoint1",
        Point::AfterClear => "after-clear",
    }
}

/// Re-executed child: abort the process at the requested scrub boundary.
#[test]
fn cache_scrub_recovery_abort_child() {
    let marker = match std::fs::read_to_string(std::env::current_dir().unwrap().join(CHILD_MARKER))
    {
        Ok(marker) => marker,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return,
        Err(error) => panic!("read scrub child marker: {error}"),
    };
    let Some((root, target)) = marker.split_once('\n') else {
        panic!("malformed scrub child marker");
    };
    let (root, target) = (root.to_owned(), target.to_owned());
    let wanted = target.clone();
    delete_with_hook(Path::new(&root), move |point| {
        if point_name(point) == wanted {
            std::process::abort();
        }
    });
    panic!("abort boundary {target} was never reached");
}

fn abort_child_at(root: &Path, point: Point) {
    let workdir = tempfile::tempdir().unwrap();
    let root_text = root.to_str().expect("test cache root is UTF-8");
    std::fs::write(
        workdir.path().join(CHILD_MARKER),
        format!("{root_text}\n{}", point_name(point)),
    )
    .unwrap();
    let status = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "cache::scrub::tests::cache_scrub_recovery_abort_child",
            "--nocapture",
        ])
        .current_dir(workdir.path())
        .status()
        .unwrap();
    assert!(!status.success(), "child must abort");
}

#[test]
fn cache_scrub_recovery_completes_without_faults() {
    let root = private_root();
    assert!(delete_with_hook(root.path(), |_| {}));
    let disk = inspect(root.path());
    assert_eq!((disk.pending, disk.wal_len, disk.leaked), (0, 0, false));
    assert_recovered(root.path());
}

#[test]
fn cache_scrub_recovery_after_abort_with_pending_set() {
    let root = private_root();
    abort_child_at(root.path(), Point::AfterCommit);
    assert_eq!(inspect(root.path()).pending, 1);
    assert_recovered(root.path());
}

#[test]
fn cache_scrub_recovery_after_vacuum_write_failure() {
    let root = private_root();
    let ok = delete_with_hook(root.path(), |point| {
        if point == Point::BeforeVacuum {
            faults::fail_main_pwrite(1);
        }
    });
    assert!(!ok, "a failed VACUUM write must fail the operation");
    assert_eq!(inspect(root.path()).pending, 1);
    assert_recovered(root.path());
}

#[test]
fn cache_scrub_recovery_after_stage_a_checkpoint_failure() {
    let root = private_root();
    let ok = delete_with_hook(root.path(), |point| {
        if point == Point::BeforeCheckpoint1 {
            faults::fail_next_wal_truncate();
        }
    });
    assert!(
        !ok,
        "an unverified Stage A checkpoint must fail the operation"
    );
    assert_eq!(inspect(root.path()).pending, 1);
    assert_recovered(root.path());
}

#[test]
fn cache_scrub_recovery_after_stage_b_checkpoint_failure() {
    let root = private_root();
    let ok = delete_with_hook(root.path(), |point| {
        if point == Point::AfterClear {
            faults::fail_next_wal_truncate();
        }
    });
    assert!(
        !ok,
        "an unverified Stage B checkpoint must fail the operation"
    );
    let disk = inspect(root.path());
    assert_eq!(disk.pending, 0);
    assert!(disk.wal_len > 0, "Stage B must leave the WAL to finalize");
    assert!(!disk.leaked, "Stage A already erased the payloads");
    assert_recovered(root.path());
}

#[test]
fn cache_scrub_recovery_after_abort_before_final_checkpoint() {
    let root = private_root();
    abort_child_at(root.path(), Point::AfterClear);
    let disk = inspect(root.path());
    assert_eq!(disk.pending, 0);
    assert!(disk.wal_len > 0);
    assert!(!disk.leaked);
    assert_recovered(root.path());
}
