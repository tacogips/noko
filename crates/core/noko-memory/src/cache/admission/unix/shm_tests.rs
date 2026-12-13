use super::*;
use std::os::unix::fs::PermissionsExt;

fn setup_wal_fixture(tmp: &tempfile::TempDir) -> (OwnedFd, [String; 4], std::fs::File, PathBuf) {
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = tmp.path().join("cache.sqlite");
    let conn = Connection::open(&path).unwrap();
    conn.execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE t(x INT); INSERT INTO t VALUES (1);")
        .unwrap();
    drop(conn);
    // Ensure -wal and -shm exist with 0600 permissions.
    for suffix in ["", "-wal", "-shm"] {
        let p = tmp.path().join(format!("cache.sqlite{suffix}"));
        if !p.exists() {
            std::fs::write(&p, b"wal-shm-seed").unwrap();
        }
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    let dir = fs::open(
        tmp.path(),
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .unwrap();
    let names = [
        "cache.sqlite".to_owned(),
        "cache.sqlite-wal".to_owned(),
        "cache.sqlite-shm".to_owned(),
        "cache.sqlite-journal".to_owned(),
    ];
    let main = std::fs::File::open(&path).unwrap();
    (dir, names, main, path)
}

#[test]
fn shm_in_place_mutation_passes_verify_and_verify_pinned() {
    let tmp = tempfile::tempdir().unwrap();
    let (dir, names, main, _path) = setup_wal_fixture(&tmp);
    let entries = Inspection::inspect(&dir, &names, None).unwrap();
    assert!(entries[SHM_INDEX].is_some());
    assert!(entries[SHM_INDEX].as_ref().unwrap().digest.is_empty());
    let inspection = Inspection {
        dir,
        names,
        entries,
        owner: None,
    };
    let sidecars = inspection.pin_sidecars().unwrap();

    // Mutate -shm bytes and length in place (same inode), as SQLite does for live connections.
    let shm_path = tmp.path().join("cache.sqlite-shm");
    let mut shm_file = std::fs::OpenOptions::new()
        .write(true)
        .open(&shm_path)
        .unwrap();
    shm_file
        .write_all(b"rewritten-wal-index-bytes-123456")
        .unwrap();
    drop(shm_file);

    inspection.verify().unwrap();
    inspection.verify_pinned(&main, &sidecars, false).unwrap();
}

#[test]
fn shm_replaced_inode_or_symlink_is_rejected() {
    let tmp = tempfile::tempdir().unwrap();
    let (dir, names, main, _path) = setup_wal_fixture(&tmp);
    let entries = Inspection::inspect(&dir, &names, None).unwrap();
    let inspection = Inspection {
        dir,
        names,
        entries,
        owner: None,
    };
    let sidecars = inspection.pin_sidecars().unwrap();

    // Replace -shm with a new file (different inode).
    let replacement = tmp.path().join("replacement.shm");
    std::fs::write(&replacement, b"foreign").unwrap();
    std::fs::set_permissions(&replacement, std::fs::Permissions::from_mode(0o600)).unwrap();
    std::fs::rename(&replacement, tmp.path().join("cache.sqlite-shm")).unwrap();

    assert!(inspection.verify().is_err());
    assert!(inspection.verify_pinned(&main, &sidecars, false).is_err());

    // Replace -shm with a symlink.
    let target = tmp.path().join("target.shm");
    std::fs::write(&target, b"target").unwrap();
    std::fs::remove_file(tmp.path().join("cache.sqlite-shm")).unwrap();
    std::os::unix::fs::symlink(&target, tmp.path().join("cache.sqlite-shm")).unwrap();

    assert!(inspection.verify().is_err());
    assert!(inspection.verify_pinned(&main, &sidecars, false).is_err());
}
