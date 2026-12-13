use super::unix::{AFTER_LOCKED_REVALIDATION, Inspection};
use noko_flock::{LockFile, LockMode};
use noko_sqlitex::turso::{Database, OpenMode, SqliteOptions, SqlitexError};
use rustix::fs::{self, Mode, OFlags};
use std::path::Path;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

fn contender_options() -> SqliteOptions {
    SqliteOptions {
        require_jsonb: false,
        enable_foreign_keys: false,
        multiprocess_wal: false,
        wait_for_locks: false,
        busy_timeout: Duration::ZERO,
        ..SqliteOptions::default()
    }
}

#[test]
fn locked_contender_child() {
    check_contender(false);
}

#[test]
fn unlocked_contender_child() {
    check_contender(true);
}

fn check_contender(expect_available: bool) {
    let root = std::env::current_dir().unwrap();
    let path = root.join("locked.cache.sqlite");
    if !path.is_file() {
        return;
    }
    let lock = LockFile::open(&root.join(".cache-open.lock")).unwrap();
    let acquired = lock.try_lock(LockMode::Exclusive).unwrap();
    assert_eq!(acquired, expect_available, "coordination lock");
    if acquired {
        lock.unlock().unwrap();
    }
    // A separate process opening the cache writable must observe the exclusive
    // main-inode lock held by the admitted cache.
    let result = Database::open(
        &path,
        OpenMode::ReadWriteExisting,
        &contender_options(),
        CancellationToken::new(),
    );
    if expect_available {
        let db = result.unwrap();
        db.connection().execute_batch("BEGIN IMMEDIATE").unwrap();
        db.connection().execute_batch("ROLLBACK").unwrap();
    } else {
        let error = result.err().expect("writer must be excluded");
        assert!(
            error.is_busy() || matches!(error, SqlitexError::Driver(_)),
            "writer result: {error:?}"
        );
    }
    println!("checked cache lock state");
}

fn run_contender(root: &Path, available: bool) {
    let fixture = if available {
        "cache::admission::tests::unlocked_contender_child"
    } else {
        "cache::admission::tests::locked_contender_child"
    };
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", fixture, "--nocapture"])
        .current_dir(root)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "child: {} {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("checked cache lock state"));
}

#[test]
fn production_locked_revalidation_excludes_both_contenders() {
    use std::os::unix::fs::PermissionsExt;
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = crate::cache::CacheStore::new(tmp.path());
    let entry = crate::cache::CachePut {
        key: "a".into(),
        fetched_at: "2023-11-14T22:13:20.000Z".into(),
        payload: serde_json::json!({"v": 1}),
        protect_from_eviction: false,
    };
    store
        .put(
            "locked",
            "scope",
            std::slice::from_ref(&entry),
            1_700_000_000_000,
        )
        .unwrap();
    let called = std::rc::Rc::new(std::cell::Cell::new(false));
    AFTER_LOCKED_REVALIDATION.with(|hook| {
        let root = tmp.path().to_owned();
        let called = called.clone();
        *hook.borrow_mut() = Some(Box::new(move || {
            called.set(true);
            run_contender(&root, false);
        }));
    });
    store
        .put("locked", "scope", &[entry], 1_700_000_000_000)
        .unwrap();
    assert!(called.get(), "locked revalidation hook must run");
    run_contender(tmp.path(), true);
}

#[test]
fn wal_refuses_a_sidecar_replaced_after_locked_revalidation() {
    use crate::cache::{CachePut, CacheStore};
    use std::os::unix::fs::PermissionsExt;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = CacheStore::new(&root);
    let entry = CachePut {
        key: "before".into(),
        fetched_at: "2023-11-14T22:13:20.000Z".into(),
        payload: serde_json::json!({"value": 1}),
        protect_from_eviction: false,
    };
    store
        .put("bound", "scope", &[entry], 1_700_000_000_000)
        .unwrap();
    let main = root.join("bound.cache.sqlite");
    let wal = root.join("bound.cache.sqlite-wal");
    let saved = root.join("original-wal");
    std::fs::set_permissions(&main, std::fs::Permissions::from_mode(0o644)).unwrap();
    let before = std::fs::read(&main).unwrap();
    let marker = b"synthetic replacement";
    AFTER_LOCKED_REVALIDATION.with(|hook| {
        let wal = wal.clone();
        let saved = saved.clone();
        *hook.borrow_mut() = Some(Box::new(move || {
            std::fs::rename(&wal, &saved).unwrap();
            std::fs::write(wal, marker).unwrap();
        }));
    });
    let replacement = CachePut {
        key: "after".into(),
        fetched_at: "2023-11-14T22:13:20.000Z".into(),
        payload: serde_json::json!({"value": 2}),
        protect_from_eviction: false,
    };
    let result = store.put("bound", "scope", &[replacement], 1_700_000_000_000);
    assert!(result.is_err());
    AFTER_LOCKED_REVALIDATION.with(|hook| assert!(hook.borrow_mut().take().is_none()));
    assert_eq!(std::fs::read(&wal).unwrap(), marker);
    assert_eq!(std::fs::read(&main).unwrap(), before);
    assert_eq!(
        std::fs::metadata(&main).unwrap().permissions().mode() & 0o777,
        0o644
    );
}

#[test]
fn locked_revalidation_rejects_path_and_sidecar_drift() {
    for replace_main in [true, false] {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("cache.sqlite");
        let replacement = tmp.path().join("replacement");
        let saved = tmp.path().join("saved");
        std::fs::write(&path, b"SQLite format 3\0 synthetic main image").unwrap();
        std::fs::write(&replacement, b"foreign replacement").unwrap();
        let original = std::fs::read(&path).unwrap();
        let dir = fs::open(
            tmp.path(),
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .unwrap();
        let names = Inspection::names("cache.sqlite");
        let entries = Inspection::inspect(&dir, &names, None).unwrap();
        let inspection = Inspection {
            dir,
            names,
            entries,
            owner: None,
        };
        let main = std::fs::File::open(&path).unwrap();
        let sidecars = inspection.pin_sidecars().unwrap();
        inspection.verify_pinned(&main, &sidecars).unwrap();
        if replace_main {
            std::fs::rename(&path, &saved).unwrap();
            std::fs::rename(&replacement, &path).unwrap();
        } else {
            std::fs::rename(&replacement, tmp.path().join("cache.sqlite-tshm")).unwrap();
        }
        assert!(inspection.verify_pinned(&main, &sidecars).is_err());
        drop(sidecars);
        drop(main);
        assert_eq!(
            std::fs::read(if replace_main { &saved } else { &path }).unwrap(),
            original
        );
        assert_eq!(
            std::fs::read(if replace_main {
                path
            } else {
                tmp.path().join("cache.sqlite-tshm")
            })
            .unwrap(),
            b"foreign replacement"
        );
    }
}
