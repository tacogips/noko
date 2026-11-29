#![cfg(unix)]
use noko_fsafe::{
    FileKind, FsafeError, Root, SyncMode, current_euid, realpath_longest_prefix, standardize_path,
};
use std::io::Write;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};

#[test]
fn tree_copy_seal_remove_and_sync() {
    let temp = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(temp.path().join("source/sub")).unwrap();
    std::fs::write(temp.path().join("source/run"), b"run").unwrap();
    std::fs::write(temp.path().join("source/sub/data"), b"data").unwrap();
    std::fs::set_permissions(
        temp.path().join("source/run"),
        std::fs::Permissions::from_mode(0o4755),
    )
    .unwrap();
    let root = Root::open(temp.path(), false, None).unwrap();
    assert!(matches!(
        root.copy_tree("source", &root, "source/nested"),
        Err(FsafeError::InvalidPath)
    ));
    assert!(!temp.path().join("source/nested").exists());
    std::fs::write(temp.path().join("sibling"), b"untouched").unwrap();
    root.copy_tree("source", &root, "copy").unwrap();
    assert_eq!(
        std::fs::read(temp.path().join("copy/sub/data")).unwrap(),
        b"data"
    );
    assert!(matches!(
        root.copy_tree("source", &root, "copy"),
        Err(FsafeError::AlreadyExists)
    ));
    assert_eq!(std::fs::read(temp.path().join("copy/run")).unwrap(), b"run");
    assert_eq!(
        std::fs::metadata(temp.path().join("copy/run"))
            .unwrap()
            .mode()
            & 0o7777,
        0o755
    );
    for mode in [SyncMode::StandardFsync, SyncMode::FullBarrier] {
        root.sync_tree("copy", mode).unwrap();
    }
    root.seal_execution_readonly("copy").unwrap();
    assert_eq!(
        std::fs::metadata(temp.path().join("copy/run"))
            .unwrap()
            .mode()
            & 0o777,
        0o500
    );
    assert_eq!(
        std::fs::metadata(temp.path().join("copy/sub/data"))
            .unwrap()
            .mode()
            & 0o777,
        0o400
    );
    for name in ["copy", "copy/sub"] {
        assert_eq!(
            std::fs::metadata(temp.path().join(name)).unwrap().mode() & 0o777,
            0o500
        );
    }
    root.remove_sealed_tree("copy").unwrap();
    assert_eq!(
        std::fs::read(temp.path().join("sibling")).unwrap(),
        b"untouched"
    );
    assert!(!temp.path().join("copy").exists());
    let source = root.open_dir("source").unwrap();
    source.seal_readonly().unwrap();
    root.remove_sealed_tree("source").unwrap();
}
#[test]
fn stat_lock_mutation_and_symlink_safety() {
    let temp = tempfile::tempdir().unwrap();
    let root = Root::open(temp.path(), false, None).unwrap();
    root.mkdir_at("d", 0o700).unwrap();
    let (mut file, info) = root.open_lock_file("d/lock", 0o600).unwrap();
    file.write_all(b"lock").unwrap();
    file.sync_all().unwrap();
    let clone = file.try_clone().unwrap();
    assert_eq!(root.stat_at("d/lock").unwrap().info.identity, info.identity);
    assert_eq!(clone.metadata().unwrap().ino(), info.identity.ino);
    let stat = root.stat_at("d/lock").unwrap();
    let metadata = std::fs::symlink_metadata(temp.path().join("d/lock")).unwrap();
    assert_eq!(stat.info.kind, FileKind::Regular);
    assert_eq!(
        (
            stat.info.identity.dev,
            stat.info.identity.ino,
            stat.info.size,
            stat.info.mode
        ),
        (
            metadata.dev(),
            metadata.ino(),
            metadata.size(),
            metadata.mode()
        )
    );
    assert_eq!(
        stat.mtime_ns,
        i128::from(metadata.mtime()) * 1_000_000_000 + i128::from(metadata.mtime_nsec())
    );
    assert!(stat.mtime_ns > 0);
    let (_, reopened) = root.open_lock_file("d/lock", 0o600).unwrap();
    assert_eq!(reopened.identity, info.identity);
    assert!(matches!(
        root.open_lock_file("d", 0o600),
        Err(FsafeError::NotRegular)
    ));
    assert!(
        std::process::Command::new("/usr/bin/mkfifo")
            .arg(temp.path().join("fifo"))
            .status()
            .unwrap()
            .success()
    );
    assert_eq!(root.stat_at("fifo").unwrap().info.kind, FileKind::Special);
    assert!(matches!(
        root.remove_sealed_tree("fifo"),
        Err(FsafeError::SpecialFile)
    ));
    assert_eq!(root.stat_at("d").unwrap().info.kind, FileKind::Directory);
    root.rename_at("d/lock", "d/renamed").unwrap();
    assert_eq!(root.names_at("d").unwrap(), vec!["renamed"]);
    root.unlink_at("d/renamed").unwrap();
    root.sync_dir(SyncMode::StandardFsync).unwrap();
    symlink("d", temp.path().join("link")).unwrap();
    assert_eq!(root.stat_at("link").unwrap().info.kind, FileKind::Symlink);
    assert!(matches!(
        root.remove_sealed_tree("link"),
        Err(FsafeError::Symlink)
    ));
    assert!(matches!(
        root.open_lock_file("link", 0o600),
        Err(FsafeError::Symlink)
    ));
    symlink("../link", temp.path().join("d/link")).unwrap();
    assert!(matches!(
        root.copy_tree("d", &root, "bad"),
        Err(FsafeError::Symlink)
    ));
    assert!(matches!(
        root.seal_execution_readonly("d"),
        Err(FsafeError::Symlink)
    ));
}
#[test]
fn path_helpers() {
    let temp = tempfile::tempdir().unwrap();
    let candidate = temp.path().join("missing/child");
    assert_eq!(
        realpath_longest_prefix(&candidate).unwrap(),
        std::fs::canonicalize(temp.path())
            .unwrap()
            .join("missing/child")
    );
    assert!(realpath_longest_prefix(&temp.path().join("missing/../x")).is_err());
    assert!(standardize_path(std::path::Path::new("")).is_err());
    assert!(
        standardize_path(std::path::Path::new("a/../b"))
            .unwrap()
            .is_absolute()
    );
    assert_eq!(current_euid(), rustix::process::geteuid().as_raw());
}
