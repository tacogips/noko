#![cfg(unix)]
use noko_fsafe::{has_extended_acl, staging_parent_acl_safe};
use std::fs::File;

#[test]
fn clean_file_and_directory() {
    let dir = tempfile::tempdir().unwrap();
    let directory = File::open(dir.path()).unwrap();
    let file = File::create(dir.path().join("file")).unwrap();
    for fd in [&directory, &file] {
        assert!(!has_extended_acl(fd).unwrap());
        assert!(staging_parent_acl_safe(fd).unwrap());
    }
}

#[cfg(target_os = "macos")]
#[test]
fn live_darwin_acl_variants() {
    use std::process::Command;
    for (acl, safe) in [
        ("everyone deny delete", true),
        ("everyone allow list", false),
        ("everyone deny delete,directory_inherit", false),
        ("everyone deny delete,file_inherit", false),
        ("everyone deny add_file", false),
        ("everyone deny delete_child", false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        assert!(
            Command::new("chmod")
                .args(["+a", acl])
                .arg(dir.path())
                .status()
                .unwrap()
                .success(),
            "{acl}"
        );
        let fd = File::open(dir.path()).unwrap();
        assert!(has_extended_acl(&fd).unwrap(), "{acl}");
        assert_eq!(staging_parent_acl_safe(&fd).unwrap(), safe, "{acl}");
    }
}

#[cfg(target_os = "macos")]
#[test]
fn darwin_non_filesystem_descriptor_fails() {
    use std::os::unix::net::UnixStream;
    let (fd, _) = UnixStream::pair().unwrap();
    assert!(matches!(
        has_extended_acl(&fd),
        Err(noko_fsafe::FsafeError::Io {
            op: "fgetattrlist",
            ..
        })
    ));
    assert!(matches!(
        staging_parent_acl_safe(&fd),
        Err(noko_fsafe::FsafeError::Io {
            op: "fgetattrlist",
            ..
        })
    ));
}

#[cfg(target_os = "linux")]
#[test]
fn live_linux_acl_when_supported() {
    use std::process::Command;
    let dir = tempfile::tempdir().unwrap();
    let result = Command::new("setfacl")
        .args(["-m", "u:12345:r-x"])
        .arg(dir.path())
        .output();
    match result {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
        Err(e) => panic!("setfacl failed to launch: {e}"),
        Ok(output)
            if !output.status.success()
                && (String::from_utf8_lossy(&output.stderr)
                    .contains("Operation not supported")
                    || String::from_utf8_lossy(&output.stderr).contains("Not supported")) =>
        {
            return;
        }
        Ok(output) => assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        ),
    }
    let fd = File::open(dir.path()).unwrap();
    assert!(has_extended_acl(&fd).unwrap());
    assert!(!staging_parent_acl_safe(&fd).unwrap());
}

#[cfg(target_os = "macos")]
#[test]
fn acl_free_write_refuses_inherited_file_permissions() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    assert!(
        std::process::Command::new("/bin/chmod")
            .args(["+a", "everyone allow read,file_inherit"])
            .arg(&path)
            .status()
            .unwrap()
            .success()
    );
    let root = noko_fsafe::Root::open(&path, true, None).unwrap();
    assert!(matches!(
        root.write_atomic_without_acl("private", b"invented fixture", 0o400),
        Err(noko_fsafe::FsafeError::PermissiveMode),
    ));
    assert!(root.names_at("").unwrap().is_empty());
}
