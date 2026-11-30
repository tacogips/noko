#![cfg(target_os = "linux")]

use std::{env, fs, io, os::unix::fs::MetadataExt, path::Path};

use noko_fsafe::Identity;
use noko_sandbox::mount_stage::MountStageRoot;
use rustix::{
    fs::{CWD, Mode, OFlags, ResolveFlags, openat2},
    mount::{MountFlags, UnmountFlags, mount, unmount},
};

#[test]
#[ignore = "requires an isolated Linux mount namespace and a protected test staging mount"]
fn native_read_only_stage_uses_the_admitted_tree() -> Result<(), Box<dyn std::error::Error>> {
    let stage_dir = env::var_os("NOKO_TEST_OCI_STAGE_ROOT").ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "NOKO_TEST_OCI_STAGE_ROOT must name a protected stage",
        )
    })?;
    let root = MountStageRoot::open(Path::new(&stage_dir))?;
    let fixture = tempfile::tempdir()?;
    let source = fixture.path().join("source");
    let nested = source.join("nested");
    let mut mounted_nested = nested.clone();
    fs::create_dir_all(&nested)?;
    fs::write(source.join("marker"), b"admitted")?;
    let source_fd = fs::File::from(openat2(
        CWD,
        &source,
        OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS,
    )?);
    let source_info = source_fd.metadata()?;
    let identity = Identity {
        dev: source_info.dev(),
        ino: source_info.ino(),
    };
    mount("tmpfs", &nested, "tmpfs", MountFlags::NODEV, None)?;

    let outcome = (|| -> Result<_, Box<dyn std::error::Error>> {
        fs::write(nested.join("nested-marker"), b"nested")?;
        let moved = fixture.path().join("admitted");
        fs::rename(&source, &moved)?;
        mounted_nested = moved.join("nested");
        fs::create_dir(&source)?;
        fs::write(source.join("marker"), b"other")?;
        let mut stage = root.stage_read_only(&source_fd, identity)?;
        let path = stage
            .path()
            .expect("verified stage exposes its path")
            .to_owned();
        let marker = fs::read(path.join("marker"));
        let nested_marker = fs::metadata(path.join("nested/nested-marker"));
        let write = fs::write(path.join("write"), b"denied");
        stage.retire()?;
        assert!(stage.path().is_none());
        Ok((path, marker, nested_marker, write))
    })();
    unmount(&mounted_nested, UnmountFlags::NOFOLLOW)?;
    let (path, marker, nested_marker, write) = outcome?;
    assert_eq!(marker?, b"admitted");
    assert_eq!(nested_marker.unwrap_err().kind(), io::ErrorKind::NotFound);
    assert_eq!(
        write.unwrap_err().raw_os_error(),
        Some(rustix::io::Errno::ROFS.raw_os_error())
    );
    assert!(!path.exists());
    Ok(())
}
