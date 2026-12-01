//! Recovery of one stage whose durable evidence survived its creator.

use super::*;

impl MountStageRoot {
    /// Retire only the stage identified by durable evidence, after engine absence is proven.
    pub(crate) fn retire_orphan(&self, name: &str, evidence: &StageEvidence) -> io::Result<()> {
        if !valid_stage_name(name)
            || evidence.placeholder.unique_mount_id != evidence.root_unique_mount_id
            || evidence.detached.unique_mount_id == evidence.root_unique_mount_id
        {
            return Err(invalid());
        }
        let root = &self.0;
        verify_root(root, evidence)?;
        let path = root.path.join(name);
        let fd = match open_directory(&root.fd, Path::new(name)) {
            Ok(fd) => fd,
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                verify_root(root, evidence)?;
                return verify_absent(root, name);
            }
            Err(error) => return Err(error),
        };
        let stamp = Stamp::read(&fd)?;
        let unique = required_unique(&fd)?;
        verify_visible(root, &path, stamp, unique)?;
        if unique == evidence.detached.unique_mount_id {
            if stamp.identity != evidence.detached.identity {
                return Err(invalid());
            }
            let table = MountTable::read()?;
            let entry = table.entry(stamp.mount_id)?;
            if entry.parent != root.stamp.mount_id
                || !entry.private
                || table.has_children(stamp.mount_id)
                || required_unique(&fd)? != unique
            {
                return Err(invalid());
            }
            verify_root(root, evidence)?;
            verify_visible(root, &path, stamp, unique)?;
            drop(fd);
            unmount(&path, UnmountFlags::NOFOLLOW)?;
        } else if unique != evidence.root_unique_mount_id {
            return Err(invalid());
        } else {
            drop(fd);
        }
        verify_root(root, evidence)?;
        let placeholder = open_directory(&root.fd, Path::new(name))?;
        check_owner(&placeholder, true)?;
        let stamp = Stamp::read(&placeholder)?;
        if stamp.identity != evidence.placeholder.identity
            || stamp.mount_id != root.stamp.mount_id
            || required_unique(&placeholder)? != evidence.root_unique_mount_id
        {
            return Err(invalid());
        }
        verify_visible(root, &path, stamp, evidence.root_unique_mount_id)?;
        verify_root(root, evidence)?;
        unlinkat(&root.fd, name, AtFlags::REMOVEDIR)?;
        verify_root(root, evidence)?;
        verify_absent(root, name)
    }
}

fn valid_stage_name(name: &str) -> bool {
    name.strip_prefix("noko-oci-").is_some_and(|id| {
        id.len() == 32
            && id
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}

fn required_unique(fd: impl AsFd) -> io::Result<u64> {
    evidence::unique_mount_id(fd)?.ok_or_else(invalid)
}

fn verify_root(root: &Root, expected: &StageEvidence) -> io::Result<()> {
    root.verify()?;
    if Stamp::read(&root.fd)? != root.stamp
        || required_unique(&root.fd)? != expected.root_unique_mount_id
        || evidence::current_context()? != (expected.boot_id.clone(), expected.mount_namespace)
    {
        return Err(invalid());
    }
    Ok(())
}

fn verify_visible(root: &Root, path: &Path, stamp: Stamp, unique: u64) -> io::Result<()> {
    let relative = open_directory(&root.fd, path.file_name().ok_or_else(invalid)?.as_ref())?;
    let absolute = open_directory(CWD, path)?;
    if Stamp::read(&relative)? != stamp
        || Stamp::read(&absolute)? != stamp
        || required_unique(&relative)? != unique
        || required_unique(&absolute)? != unique
    {
        return Err(invalid());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn accepts_only_generated_stage_names() {
        assert!(valid_stage_name(
            "noko-oci-0123456789abcdef0123456789abcdef"
        ));
        for name in [
            "../noko-oci-0123456789abcdef0123456789abcdef",
            "noko-oci-0123456789ABCDEF0123456789abcdef",
            "noko-oci-0",
            "noko-oci-0123456789abcdef0123456789abcde/",
        ] {
            assert!(!valid_stage_name(name));
        }
    }

    #[test]
    fn absence_and_context_mismatch_leave_other_entries_alone() -> io::Result<()> {
        let dir = tempfile::tempdir()?;
        let root = MountStageRoot::test_pin_synthetic(dir.path());
        let Some(unique) = evidence::unique_mount_id(&root.0.fd)? else {
            return Ok(());
        };
        let (boot_id, mount_namespace) = evidence::current_context()?;
        let mut proof = StageEvidence {
            boot_id,
            mount_namespace,
            root_unique_mount_id: unique,
            placeholder: StageObjectEvidence {
                identity: root.0.stamp.identity,
                unique_mount_id: unique,
            },
            detached: StageObjectEvidence {
                identity: root.0.stamp.identity,
                unique_mount_id: unique + 1,
            },
        };
        let name = "noko-oci-0123456789abcdef0123456789abcdef";
        fs::write(dir.path().join("other"), b"untouched")?;
        root.retire_orphan(name, &proof)?;
        fs::create_dir(dir.path().join(name))?;
        proof.boot_id = "00000000-0000-0000-0000-000000000000".to_owned();
        assert!(root.retire_orphan(name, &proof).is_err());
        assert!(dir.path().join(name).is_dir());
        assert_eq!(fs::read(dir.path().join("other"))?, b"untouched");
        Ok(())
    }

    #[test]
    fn exact_placeholder_is_removed_and_wrong_identity_is_retained() -> io::Result<()> {
        if rustix::process::geteuid().as_raw() != 0 {
            return Ok(());
        }
        let dir = tempfile::tempdir()?;
        let root = MountStageRoot::test_pin_synthetic(dir.path());
        let Some(unique) = evidence::unique_mount_id(&root.0.fd)? else {
            return Ok(());
        };
        let (boot_id, mount_namespace) = evidence::current_context()?;
        let name = "noko-oci-0123456789abcdef0123456789abcdef";
        fs::create_dir(dir.path().join(name))?;
        rustix::fs::chmod(dir.path().join(name), Mode::RWXU)?;
        let fd = open_directory(&root.0.fd, Path::new(name))?;
        let identity = Stamp::read(fd)?.identity;
        let mut proof = StageEvidence {
            boot_id,
            mount_namespace,
            root_unique_mount_id: unique,
            placeholder: StageObjectEvidence {
                identity: root.0.stamp.identity,
                unique_mount_id: unique,
            },
            detached: StageObjectEvidence {
                identity,
                unique_mount_id: unique + 1,
            },
        };
        assert!(root.retire_orphan(name, &proof).is_err());
        assert!(dir.path().join(name).is_dir());
        proof.placeholder.identity = identity;
        root.retire_orphan(name, &proof)?;
        assert!(!dir.path().join(name).exists());
        Ok(())
    }
}
