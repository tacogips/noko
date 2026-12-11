use super::inventory;
use rustix::fs::{Mode, OFlags, open};

#[test]
fn rejects_fake_device_mismatch() {
    use std::os::unix::fs::MetadataExt;
    let temp = tempfile::tempdir().unwrap();
    std::fs::create_dir(temp.path().join("plugins")).unwrap();
    let file = std::fs::File::open(temp.path().join("plugins")).unwrap();
    let info = file.metadata().unwrap();
    let target = super::ShadowTarget {
        base: temp.path().to_path_buf(),
        relative: "plugins".into(),
        pin: file.into(),
        identity: noko_fsafe::Identity {
            dev: info.dev(),
            ino: info.ino(),
        },
        expected_children: None,
        inventory: Vec::new(),
        mtime: (info.mtime(), info.mtime_nsec()),
        ctime: (info.ctime(), info.ctime_nsec()),
        mode: info.mode(),
        uid: info.uid(),
    };
    assert!(
        !target
            .same_device_with(info.dev(), &|_| Ok(info.dev().wrapping_add(1)))
            .unwrap()
    );
}

#[test]
fn detects_nested_existing_file_mutation() {
    let temp = tempfile::tempdir().unwrap();
    let nested = temp.path().join("nested");
    std::fs::create_dir(&nested).unwrap();
    let file = nested.join("plugin");
    std::fs::write(&file, b"original").unwrap();
    let dir = open(
        temp.path(),
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .unwrap();
    let before = inventory(&dir).unwrap();
    std::fs::write(file, b"changed contents").unwrap();
    assert!(inventory(&dir).is_some_and(|after| after != before));
}
