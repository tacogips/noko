#![cfg(target_os = "linux")]

use std::{env, fs, io, os::unix::fs::MetadataExt, path::Path};

use noko_fsafe::Identity;
use noko_sandbox::mount_stage::{MountStageError, MountStageRoot};
use rustix::{
    fs::{CWD, Mode, OFlags, ResolveFlags, openat2},
    mount::{MountFlags, UnmountFlags, mount, unmount},
};

#[test]
#[ignore = "requires an isolated Linux mount namespace and a protected test staging mount"]
fn native_stage_uses_the_admitted_tree() -> Result<(), Box<dyn std::error::Error>> {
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
    let source_fd = open_source(&source)?;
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
        let writable_from_read_only = (|| {
            let fd = open_source(&path)?;
            match root.stage_writable(fd, identity) {
                Ok(mut unexpected) => {
                    unexpected.retire()?;
                    Ok(None)
                }
                Err(error) => Ok::<_, io::Error>(Some(error)),
            }
        })();
        stage.retire()?;
        assert!(stage.path().is_none());
        assert!(matches!(
            writable_from_read_only?,
            Some(MountStageError::Preparation(error))
                if error.raw_os_error() == Some(rustix::io::Errno::ROFS.raw_os_error())
        ));

        let mut writable = root.stage_writable(&source_fd, identity)?;
        let writable_path = writable
            .path()
            .expect("verified writable stage exposes its path")
            .to_owned();
        let staged_write = fs::write(writable_path.join("write"), b"admitted write");
        writable.retire()?;
        assert!(writable.path().is_none());
        staged_write?;
        assert_eq!(fs::read(moved.join("write"))?, b"admitted write");
        assert!(!source.join("write").exists());
        assert!(!writable_path.exists());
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

fn open_source(path: &Path) -> io::Result<fs::File> {
    Ok(fs::File::from(openat2(
        CWD,
        path,
        OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS,
    )?))
}
