use noko_fsafe::{FileInfo, FileKind, FsafeError, Identity, OwnerCheck, check_owner_policy};

#[test]
fn owner_policy_checks_kind_before_owner_and_exact_permissions_before_links() {
    let mut info = FileInfo {
        kind: FileKind::Special,
        size: 0,
        mode: 0o755,
        uid: 2,
        nlink: 2,
        identity: Identity { dev: 1, ino: 1 },
    };
    let mut check = OwnerCheck {
        want_dir: true,
        require_single_link: true,
        allowed_perm: Some(0o700),
    };
    assert!(matches!(
        check_owner_policy(&info, &check, 1),
        Err(FsafeError::SpecialFile)
    ));
    info.kind = FileKind::Regular;
    assert!(matches!(
        check_owner_policy(&info, &check, 1),
        Err(FsafeError::NotDirectory)
    ));
    check.want_dir = false;
    assert!(matches!(
        check_owner_policy(&info, &check, 1),
        Err(FsafeError::NotOwner)
    ));
    info.uid = 1;
    assert!(matches!(
        check_owner_policy(&info, &check, 1),
        Err(FsafeError::PermissiveMode)
    ));
    info.mode = 0o700;
    assert!(matches!(
        check_owner_policy(&info, &check, 1),
        Err(FsafeError::HardLinked)
    ));
}

#[cfg(unix)]
#[test]
fn bounded_reads_and_tree_symlinks_are_rejected() {
    use noko_fsafe::Root;
    use std::os::unix::fs::symlink;

    let temp = tempfile::tempdir().unwrap();
    std::fs::write(temp.path().join("item"), b"12345").unwrap();
    let root = Root::open(temp.path(), false, None).unwrap();
    assert_eq!(root.read_file("item", 5).unwrap(), b"12345");
    assert!(matches!(
        root.read_file("item", 4),
        Err(FsafeError::TooLarge)
    ));
    symlink("item", temp.path().join("link")).unwrap();
    assert!(matches!(root.inventory(), Err(FsafeError::Symlink)));
    assert!(matches!(
        root.remove_tree_contents(),
        Err(FsafeError::Symlink)
    ));
    assert!(temp.path().join("link").symlink_metadata().is_ok());
}

#[cfg(unix)]
#[test]
fn seal_readonly_removes_write_bits_recursively() {
    use noko_fsafe::Root;
    use std::os::unix::fs::PermissionsExt;

    let temp = tempfile::tempdir().unwrap();
    let child = temp.path().join("child");
    std::fs::create_dir(&child).unwrap();
    std::fs::write(child.join("item"), b"data").unwrap();
    let root = Root::open(temp.path(), false, None).unwrap();
    root.seal_readonly().unwrap();
    for path in [temp.path().to_owned(), child.clone(), child.join("item")] {
        assert_eq!(
            std::fs::metadata(path).unwrap().permissions().mode() & 0o222,
            0
        );
    }
    // Restore writable directories so the temporary fixture can be removed.
    std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::set_permissions(child, std::fs::Permissions::from_mode(0o700)).unwrap();
}

#[cfg(unix)]
#[test]
fn empty_and_strict_paths() {
    use noko_fsafe::{PrivateDirOptions, Root, ensure_private_dir};
    use std::{os::unix::fs::symlink, path::Path};
    for strict in [false, true] {
        assert!(matches!(
            Root::open(Path::new(""), strict, None),
            Err(FsafeError::InvalidPath)
        ));
    }
    assert!(matches!(
        ensure_private_dir(Path::new(""), &PrivateDirOptions::default()),
        Err(FsafeError::InvalidPath)
    ));
    let temp = tempfile::tempdir().unwrap();
    let canonical = temp.path().canonicalize().unwrap();
    assert!(Root::open(&canonical, true, None).is_ok());
    symlink(&canonical, canonical.join("link")).unwrap();
    assert!(matches!(
        Root::open(&canonical.join("link"), true, None),
        Err(FsafeError::Symlink)
    ));
}

#[cfg(unix)]
#[test]
fn relative_private_file_roundtrip() {
    use noko_fsafe::{read_private, write_private};
    use std::{path::Path, process::Command};
    if std::env::var_os("NOKO_FSAFE_RELATIVE_CHILD").is_some() {
        let path = Path::new("private-file");
        write_private(path, b"data").unwrap();
        let check = OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        };
        assert_eq!(read_private(path, 4, &check).unwrap(), b"data");
    } else {
        let temp = tempfile::tempdir().unwrap();
        let status = Command::new(std::env::current_exe().unwrap())
            .arg("--exact")
            .arg("relative_private_file_roundtrip")
            .env("NOKO_FSAFE_RELATIVE_CHILD", "1")
            .current_dir(temp.path())
            .status()
            .unwrap();
        assert!(status.success());
    }
}
