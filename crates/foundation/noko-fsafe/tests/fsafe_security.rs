use noko_fsafe::{
    FileInfo, FileKind, FsafeError, Identity, OwnerCheck, check_owner_policy, clean_lexical,
    split_leaf, split_rel, trim_root, valid_rel,
};
use proptest::prelude::*;

#[test]
fn lexical_boundaries() {
    for path in ["", "/a", "a/..", ".", "a//b", "a\0b"] {
        assert!(!valid_rel(path));
    }
    assert!(valid_rel("a/b/c"));
    assert_eq!(split_rel("").unwrap(), Vec::<String>::new());
    assert!(matches!(split_leaf(""), Err(FsafeError::InvalidPath)));
    assert_eq!(clean_lexical(""), ".");
    assert_eq!(clean_lexical("/a/../b"), "/b");
    assert_eq!(clean_lexical("/.."), "/");
    assert_eq!(clean_lexical("a/../.."), "..");
    assert_eq!(trim_root("/a/b", "/a/b"), Some(String::new()));
    assert_eq!(trim_root("/a/b/c", "/a"), Some("b/c".into()));
    assert_eq!(trim_root("/a/b", "/a/"), Some("b".into()));
    assert_eq!(trim_root("/ab", "/a"), None);
    assert_eq!(trim_root("/a_b/c", "/a"), None);
}

#[test]
fn owner_policy_precedence() {
    let mut info = FileInfo {
        kind: FileKind::Symlink,
        size: 0,
        mode: 0o644,
        uid: 2,
        nlink: 2,
        identity: Identity { dev: 1, ino: 1 },
    };
    let check = OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: None,
    };
    assert!(matches!(
        check_owner_policy(&info, &check, 1),
        Err(FsafeError::Symlink)
    ));
    info.kind = FileKind::Regular;
    assert!(matches!(
        check_owner_policy(&info, &check, 1),
        Err(FsafeError::NotOwner)
    ));
    info.uid = 1;
    assert!(matches!(
        check_owner_policy(&info, &check, 1),
        Err(FsafeError::PermissiveMode)
    ));
    info.mode = 0o600;
    assert!(matches!(
        check_owner_policy(&info, &check, 1),
        Err(FsafeError::HardLinked)
    ));
}

proptest! {
    #[test]
    fn lexical_clean_is_idempotent(p in prop_oneof![".*", "[abc./]{0,24}"]) { let clean = clean_lexical(&p); prop_assert_eq!(clean_lexical(&clean), clean); }
    #[test]
    fn valid_paths_are_already_clean(p in prop_oneof![".*", "[abc./]{0,24}", "[abc]+(/[abc]+){1,4}"]) { if valid_rel(&p) { prop_assert_eq!(clean_lexical(&p), p); } }
    #[test]
    fn trim_respects_boundary(p in prop_oneof![".*", "[abc./]{0,24}"], r in prop_oneof![".*", "[abc./]{0,24}"]) { if let Some(rel) = trim_root(&p, &r) { let prefix = if r.ends_with('/') { r.clone() } else { format!("{r}/") }; prop_assert!(p == r || p.starts_with(&prefix)); let reconstructed = format!("{prefix}{rel}"); prop_assert!((p == r && rel.is_empty()) || p == reconstructed); } }
    #[test]
    fn trim_structured_boundaries(root in "/[abc]{1,8}(/[abc]{1,8}){0,3}", rel in "[abc]{1,8}(/[abc]{1,8}){0,3}", suffix in "[abc_]{1,8}") {
        prop_assert_eq!(trim_root(&root, &root), Some(String::new()));
        let child = format!("{root}/{rel}");
        prop_assert_eq!(trim_root(&child, &root), Some(rel.clone()));
        prop_assert_eq!(trim_root(&child, &format!("{root}/")), Some(rel));
        prop_assert_eq!(trim_root(&format!("{root}{suffix}"), &root), None);
    }
}

#[cfg(unix)]
#[test]
fn root_refuses_links_and_exclusive_rename_preserves_target() {
    use noko_fsafe::Root;
    use std::os::unix::fs::symlink;
    let temp = tempfile::tempdir().unwrap();
    std::fs::create_dir(temp.path().join("dir")).unwrap();
    std::fs::write(temp.path().join("dir/a"), b"a").unwrap();
    std::fs::write(temp.path().join("b"), b"b").unwrap();
    symlink("dir", temp.path().join("link")).unwrap();
    symlink("b", temp.path().join("leaf")).unwrap();
    let root = Root::open(temp.path(), false, None).unwrap();
    assert!(matches!(
        root.read_file("link/a", 10),
        Err(FsafeError::Symlink)
    ));
    assert!(matches!(
        root.read_file("leaf", 10),
        Err(FsafeError::Symlink)
    ));
    assert!(matches!(
        root.write_atomic("leaf", b"changed", 0o600),
        Err(FsafeError::Symlink)
    ));
    assert_eq!(root.read_file("b", 10).unwrap(), b"b");
    assert!(matches!(
        root.rename_exclusive("dir/a", "b"),
        Err(FsafeError::AlreadyExists)
    ));
    assert_eq!(root.read_file("b", 10).unwrap(), b"b");
}

#[cfg(unix)]
#[test]
fn root_tracks_rename_and_cleans_faulted_temp() {
    use noko_fsafe::{FaultHooks, FaultPoint, Root};
    use std::sync::Arc;
    struct Fail;
    impl FaultHooks for Fail {
        fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
            if point == FaultPoint::BeforeRename {
                Err(FsafeError::FaultInjected(point, "test".into()))
            } else {
                Ok(())
            }
        }
    }
    let temp = tempfile::tempdir().unwrap();
    let original = temp.path().join("old");
    std::fs::create_dir(&original).unwrap();
    std::fs::write(original.join("item"), b"old").unwrap();
    let root = Root::open(&original, false, Some(Arc::new(Fail))).unwrap();
    let moved = temp.path().join("new");
    std::fs::rename(original, &moved).unwrap();
    assert_eq!(root.stable_path().unwrap(), moved.canonicalize().unwrap());
    assert!(root.write_atomic("item", b"new", 0o600).is_err());
    assert_eq!(root.read_file("item", 10).unwrap(), b"old");
    assert_eq!(std::fs::read_dir(moved).unwrap().count(), 1);
}

#[cfg(unix)]
#[test]
fn private_rejects_fifo_and_hardlinks() {
    use noko_fsafe::{read_private, write_private};
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let check = OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: None,
    };
    assert!(
        std::process::Command::new("mkfifo")
            .arg("-m")
            .arg("600")
            .arg(dir.join("fifo"))
            .status()
            .unwrap()
            .success()
    );
    assert!(matches!(
        read_private(&dir.join("fifo"), 10, &check),
        Err(FsafeError::SpecialFile)
    ));
    write_private(&dir.join("file"), b"private").unwrap();
    assert_eq!(
        read_private(&dir.join("file"), 20, &check).unwrap(),
        b"private"
    );
    std::fs::hard_link(dir.join("file"), dir.join("second")).unwrap();
    assert!(matches!(
        read_private(&dir.join("file"), 20, &check),
        Err(FsafeError::HardLinked)
    ));
}

#[cfg(unix)]
#[test]
fn container_inventory_and_destroy() {
    use noko_fsafe::Container;
    let temp = tempfile::tempdir().unwrap();
    let container = Container::create(temp.path(), "noko-").unwrap();
    container
        .root()
        .write_atomic("file", b"hello", 0o600)
        .unwrap();
    assert_eq!(container.root().inventory().unwrap().len(), 1);
    container.require_identity().unwrap();
    let path = container.path().to_owned();
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(
        std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o700
    );
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    assert!(matches!(
        Container::open(&path, "noko-"),
        Err(FsafeError::PermissiveMode)
    ));
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    container.destroy().unwrap();
    assert!(!path.exists());
}

#[cfg(unix)]
#[test]
fn failure_cleanup_and_directory_target() {
    use noko_fsafe::{FaultHooks, FaultPoint, Root};
    use std::sync::Arc;
    struct Fail;
    impl FaultHooks for Fail {
        fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
            if point == FaultPoint::AfterTempWrite {
                Err(FsafeError::FaultInjected(point, "test".into()))
            } else {
                Ok(())
            }
        }
    }
    let temp = tempfile::tempdir().unwrap();
    std::fs::create_dir(temp.path().join("existing")).unwrap();
    std::fs::write(temp.path().join("source"), b"source").unwrap();
    let root = Root::open(temp.path(), false, Some(Arc::new(Fail))).unwrap();
    assert!(matches!(
        root.rename_exclusive("source", "existing"),
        Err(FsafeError::AlreadyExists)
    ));
    assert!(root.write_atomic("source", b"changed", 0o600).is_err());
    assert_eq!(root.read_file("source", 20).unwrap(), b"source");
    assert_eq!(std::fs::read_dir(temp.path()).unwrap().count(), 2);
}

#[cfg(target_os = "macos")]
#[test]
fn root_owned_system_symlink_is_accepted_only_when_configured() {
    use noko_fsafe::{PrivateDirOptions, ensure_private_dir, read_private, write_private};
    let temp = tempfile::tempdir_in("/var/tmp").unwrap();
    let dir = temp.path().join("private");
    assert!(matches!(
        ensure_private_dir(&dir, &PrivateDirOptions::default()),
        Err(FsafeError::Symlink)
    ));
    ensure_private_dir(
        &dir,
        &PrivateDirOptions {
            allow_root_owned_symlinks: vec!["/var".into()],
        },
    )
    .unwrap();
    write_private(&dir.join("file"), b"value").unwrap();
    let check = OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: None,
    };
    assert_eq!(
        read_private(&dir.join("file"), 20, &check).unwrap(),
        b"value"
    );
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn no_descriptor_leak_in_repeated_operations() {
    use noko_fsafe::{Container, Root};
    let temp = tempfile::tempdir().unwrap();
    let fd_dir = if cfg!(target_os = "macos") {
        "/dev/fd"
    } else {
        "/proc/self/fd"
    };
    let count = || std::fs::read_dir(fd_dir).unwrap().count();
    let before = count();
    for _ in 0..128 {
        let container = Container::create(temp.path(), "noko-").unwrap();
        let path = container.path().to_owned();
        let root = Root::open(&path, false, None).unwrap();
        root.write_atomic("item", b"data", 0o600).unwrap();
        assert_eq!(root.read_file("item", 10).unwrap(), b"data");
        drop(root);
        container.destroy().unwrap();
    }
    assert_eq!(count(), before);
}

#[cfg(unix)]
#[test]
fn post_rename_faults_leave_complete_destination_and_no_temp() {
    use noko_fsafe::{FaultHooks, FaultPoint, Root};
    use std::sync::Arc;
    struct Fail(FaultPoint);
    impl FaultHooks for Fail {
        fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
            if point == self.0 {
                Err(FsafeError::FaultInjected(point, "test".into()))
            } else {
                Ok(())
            }
        }
    }
    for point in [FaultPoint::AfterRename, FaultPoint::BeforeDirSync] {
        let temp = tempfile::tempdir().unwrap();
        std::fs::write(temp.path().join("item"), b"old").unwrap();
        let root = Root::open(temp.path(), false, Some(Arc::new(Fail(point)))).unwrap();
        assert!(matches!(
            root.write_atomic("item", b"new", 0o600),
            Err(FsafeError::FaultInjected(_, _))
        ));
        assert_eq!(root.read_file("item", 10).unwrap(), b"new");
        assert_eq!(std::fs::read_dir(temp.path()).unwrap().count(), 1);
    }
}

#[cfg(unix)]
#[test]
fn tree_hooks_stop_before_touching_selected_entries() {
    use noko_fsafe::{FaultHooks, FaultPoint, Root};
    use std::sync::Arc;
    struct Fail(FaultPoint);
    impl FaultHooks for Fail {
        fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
            if point == self.0 {
                Err(FsafeError::FaultInjected(point, "test".into()))
            } else {
                Ok(())
            }
        }
    }
    for point in [FaultPoint::ChildDirectory, FaultPoint::LeafFile] {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("item");
        if point == FaultPoint::ChildDirectory {
            std::fs::create_dir(&path).unwrap();
        } else {
            std::fs::write(&path, b"data").unwrap();
        }
        let root = Root::open(temp.path(), false, Some(Arc::new(Fail(point)))).unwrap();
        assert!(matches!(
            root.inventory(),
            Err(FsafeError::FaultInjected(_, _))
        ));
        assert!(matches!(
            root.remove_tree_contents(),
            Err(FsafeError::FaultInjected(_, _))
        ));
        assert!(path.exists());
    }
}

#[cfg(unix)]
#[test]
fn tree_rejects_leaf_replaced_during_hook() {
    use noko_fsafe::{FaultHooks, FaultPoint, Root};
    use std::{path::PathBuf, sync::Arc};
    struct Replace(PathBuf);
    impl FaultHooks for Replace {
        fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
            if point == FaultPoint::LeafFile {
                std::fs::rename(self.0.join("item"), self.0.join("original")).unwrap();
                std::fs::write(self.0.join("item"), b"replacement").unwrap();
            }
            Ok(())
        }
    }
    let temp = tempfile::tempdir().unwrap();
    std::fs::write(temp.path().join("item"), b"original").unwrap();
    let root = Root::open(
        temp.path(),
        false,
        Some(Arc::new(Replace(temp.path().into()))),
    )
    .unwrap();
    assert!(matches!(
        root.remove_tree_contents(),
        Err(FsafeError::IdentityChanged)
    ));
    assert_eq!(
        std::fs::read(temp.path().join("item")).unwrap(),
        b"replacement"
    );
}

#[cfg(unix)]
#[test]
fn concurrent_private_directory_creation_and_hostile_leaves() {
    use noko_fsafe::{PrivateDirOptions, ensure_private_dir};
    use std::{
        os::unix::fs::symlink,
        sync::{Arc, Barrier},
    };
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    for n in 0..20 {
        let target = base.join(format!("{n}/nested"));
        let barrier = Arc::new(Barrier::new(12));
        std::thread::scope(|scope| {
            let handles: Vec<_> = (0..12)
                .map(|_| {
                    let barrier = barrier.clone();
                    let target = &target;
                    scope.spawn(move || {
                        barrier.wait();
                        ensure_private_dir(target, &PrivateDirOptions::platform_defaults())
                    })
                })
                .collect();
            for handle in handles {
                handle.join().unwrap().unwrap();
            }
        });
    }
    std::fs::write(base.join("file"), b"x").unwrap();
    symlink(&base, base.join("link")).unwrap();
    for name in ["file", "link"] {
        assert!(
            ensure_private_dir(&base.join(name), &PrivateDirOptions::platform_defaults()).is_err()
        );
    }
}

#[cfg(target_os = "macos")]
#[test]
fn platform_defaults_allow_macos_tmp() {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    noko_fsafe::ensure_private_dir(
        &temp.path().join("private"),
        &noko_fsafe::PrivateDirOptions::platform_defaults(),
    )
    .unwrap();
}
