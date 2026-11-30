use noko_fsafe::{FsafeError, Identity, Root, StatInfo, SyncMode};

use super::{PublishError, old_file, stat_optional};

pub(in crate::publish) enum RecordWriteFailure {
    NotPublished(PublishError),
    Uncertain(PublishError),
}

impl RecordWriteFailure {
    fn cause(self) -> PublishError {
        match self {
            Self::NotPublished(error) | Self::Uncertain(error) => error,
        }
    }
}

pub(in crate::publish) fn publish_file(
    root: &Root,
    leaf: &str,
    before_stat: Option<StatInfo>,
    before_bytes: Option<&(Vec<u8>, u32)>,
    bytes: &[u8],
    mode: u32,
) -> Result<(Identity, u32), PublishError> {
    publish_file_observed(
        root,
        leaf,
        before_stat,
        before_bytes,
        bytes,
        mode,
        || Ok(()),
    )
    .map_err(RecordWriteFailure::cause)
}

pub(in crate::publish) fn publish_file_observed(
    root: &Root,
    leaf: &str,
    before_stat: Option<StatInfo>,
    before_bytes: Option<&(Vec<u8>, u32)>,
    bytes: &[u8],
    mode: u32,
    validate_parent: impl Fn() -> Result<(), PublishError>,
) -> Result<(Identity, u32), RecordWriteFailure> {
    use RecordWriteFailure::{NotPublished, Uncertain};

    let nonce = uuid::Uuid::new_v4();
    let stage = format!(".noko-publish-file-stage-{nonce}");
    let backup = format!(".noko-publish-file-backup-{nonce}");
    let prepare = || -> Result<_, PublishError> {
        if !noko_fsafe::valid_component(leaf.as_bytes()) {
            return Err(FsafeError::InvalidPath.into());
        }
        if stat_optional(root, &stage)?.is_some() || stat_optional(root, &backup)?.is_some() {
            return Err(FsafeError::AlreadyExists.into());
        }
        root.write_atomic(&stage, bytes, mode)?;
        let staged = root.stat_at(&stage)?;
        let staged_mode = staged.info.mode & 0o777;
        if staged_mode & !mode != 0 {
            return Err(FsafeError::PermissiveMode.into());
        }
        let staged_bytes = (bytes.to_vec(), staged_mode);
        require_file(root, &stage, Some(staged), Some(&staged_bytes))?;
        Ok((staged, staged_bytes))
    };
    let (staged, staged_bytes) = prepare().map_err(NotPublished)?;
    if let Err(error) =
        validate_parent().and_then(|()| require_file(root, leaf, before_stat, before_bytes))
    {
        discard_stage(root, &stage, staged, &staged_bytes).map_err(NotPublished)?;
        return Err(NotPublished(error));
    }

    if let Some(before) = before_stat {
        root.rename_exclusive(leaf, &backup)
            .map_err(|error| Uncertain(error.into()))?;
        // A failed witness here may mean an independent file moved. Keep
        // both recorded paths for inspection rather than moving it again.
        require_file(root, &backup, Some(before), before_bytes).map_err(Uncertain)?;
        validate_parent().map_err(Uncertain)?;
    }
    if let Err(error) = root.rename_exclusive(&stage, leaf) {
        let witness = || -> Result<(), PublishError> {
            // The exact single-link candidate still sits at its private
            // name, so it cannot have reached the trust-record leaf.
            require_file(root, &stage, Some(staged), Some(&staged_bytes))?;
            if before_stat.is_some() {
                require_file(root, &backup, before_stat, before_bytes)?;
                if stat_optional(root, leaf)?.is_none() {
                    root.rename_exclusive(&backup, leaf)?;
                    require_file(root, leaf, before_stat, before_bytes)?;
                }
            }
            Ok(())
        };
        witness().map_err(Uncertain)?;
        discard_stage(root, &stage, staged, &staged_bytes).map_err(NotPublished)?;
        return Err(NotPublished(error.into()));
    }

    let complete = || -> Result<(), PublishError> {
        validate_parent()?;
        require_file(root, leaf, Some(staged), Some(&staged_bytes))?;
        root.sync_dir(SyncMode::FullBarrier)?;
        if before_stat.is_some() {
            require_file(root, &backup, before_stat, before_bytes)?;
            root.unlink_at(&backup)?;
            root.sync_dir(SyncMode::FullBarrier)?;
        }
        Ok(())
    };
    complete().map_err(Uncertain)?;
    Ok((staged.info.identity, staged_bytes.1))
}

fn discard_stage(
    root: &Root,
    stage: &str,
    stat: StatInfo,
    bytes: &(Vec<u8>, u32),
) -> Result<(), PublishError> {
    require_file(root, stage, Some(stat), Some(bytes))?;
    root.unlink_at(stage)?;
    root.sync_dir(SyncMode::FullBarrier)?;
    Ok(())
}

fn require_file(
    root: &Root,
    leaf: &str,
    expected: Option<StatInfo>,
    bytes: Option<&(Vec<u8>, u32)>,
) -> Result<(), PublishError> {
    if root.names_at("")?.iter().any(|name| name == leaf) != expected.is_some()
        || expected.is_some_and(|info| info.info.nlink != 1)
        || stat_optional(root, leaf)? != expected
        || old_file(root, leaf)?.as_ref() != bytes
        || stat_optional(root, leaf)? != expected
    {
        return Err(FsafeError::IdentityChanged.into());
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use noko_fsafe::{FaultHooks, FaultPoint};
    use std::{fs, os::unix::fs::MetadataExt, path::PathBuf, sync::Arc};

    struct InstallIndependentLeaf {
        directory: PathBuf,
        replace_existing: bool,
    }

    impl FaultHooks for InstallIndependentLeaf {
        fn at(&self, point: FaultPoint, relative: &str) -> Result<(), FsafeError> {
            if point == FaultPoint::AfterTempWrite
                && relative.starts_with(".noko-publish-file-stage-")
            {
                let destination = self.directory.join("record.json");
                if self.replace_existing {
                    fs::rename(&destination, self.directory.join("previous.json")).unwrap();
                }
                fs::write(destination, b"independent").unwrap();
            }
            Ok(())
        }
    }

    #[test]
    fn checked_publication_preserves_an_independent_leaf_during_preparation() {
        for replace_existing in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let path = temp.path().canonicalize().unwrap();
            let destination = path.join("record.json");
            if replace_existing {
                fs::write(&destination, b"previous").unwrap();
            }
            let previous_inode = fs::metadata(&destination)
                .ok()
                .map(|metadata| metadata.ino());
            let root = Root::open(
                &path,
                true,
                Some(Arc::new(InstallIndependentLeaf {
                    directory: path.clone(),
                    replace_existing,
                })),
            )
            .unwrap();
            let prior_stat = stat_optional(&root, "record.json").unwrap();
            let prior_bytes = old_file(&root, "record.json").unwrap();
            assert!(matches!(
                publish_file(
                    &root,
                    "record.json",
                    prior_stat,
                    prior_bytes.as_ref(),
                    b"new",
                    0o644
                ),
                Err(PublishError::Filesystem(FsafeError::IdentityChanged))
            ));
            assert_eq!(fs::read(&destination).unwrap(), b"independent");
            if let Some(previous_inode) = previous_inode {
                let saved = path.join("previous.json");
                assert_eq!(fs::read(&saved).unwrap(), b"previous");
                assert_eq!(fs::metadata(saved).unwrap().ino(), previous_inode);
            }
            assert!(
                !root
                    .names_at("")
                    .unwrap()
                    .iter()
                    .any(|name| name.starts_with(".noko-"))
            );
        }
    }

    #[test]
    fn foreign_record_before_exclusive_install_keeps_exact_old_trust_backup() {
        use std::cell::Cell;

        let temporary = tempfile::tempdir().unwrap();
        let path = temporary.path().canonicalize().unwrap();
        let root = Root::open(&path, true, None).unwrap();
        fs::write(path.join("record.json"), b"old trust record").unwrap();
        fs::write(path.join("foreign"), b"foreign trust record").unwrap();
        let old = root.stat_at("record.json").unwrap().info.identity;
        let prior = root.stat_at("record.json").unwrap();
        let bytes = old_file(&root, "record.json").unwrap();
        let foreign = root.stat_at("foreign").unwrap().info.identity;
        let checks = Cell::new(0);
        let result = publish_file_observed(
            &root,
            "record.json",
            Some(prior),
            bytes.as_ref(),
            b"our trust record",
            0o644,
            || {
                checks.set(checks.get() + 1);
                if checks.get() == 2 {
                    assert!(!path.join("record.json").exists());
                    fs::rename(path.join("foreign"), path.join("record.json")).unwrap();
                }
                Ok(())
            },
        );
        assert!(matches!(result, Err(RecordWriteFailure::NotPublished(_))));
        let names = root.names_at("").unwrap();
        let backup = names
            .iter()
            .find(|leaf| leaf.starts_with(".noko-publish-file-backup-"))
            .unwrap();
        assert!(
            !names
                .iter()
                .any(|leaf| leaf.starts_with(".noko-publish-file-stage-"))
        );
        assert_eq!(root.stat_at(backup).unwrap().info.identity, old);
        assert_eq!(fs::read(path.join(backup)).unwrap(), b"old trust record");
        assert_eq!(root.stat_at("record.json").unwrap().info.identity, foreign);
        assert_eq!(
            fs::read(path.join("record.json")).unwrap(),
            b"foreign trust record"
        );
    }

    #[test]
    fn unknown_record_postimage_retains_both_writer_generations() {
        use std::cell::Cell;

        let temporary = tempfile::tempdir().unwrap();
        let path = temporary.path().canonicalize().unwrap();
        let root = Root::open(&path, true, None).unwrap();
        fs::write(path.join("record.json"), b"old trust record").unwrap();
        let old = root.stat_at("record.json").unwrap();
        let old_bytes = old_file(&root, "record.json").unwrap();
        fs::write(path.join("outside"), b"independent replacement").unwrap();
        let outside = fs::metadata(path.join("outside")).unwrap().ino();
        let validations = Cell::new(0);
        let outcome = publish_file_observed(
            &root,
            "record.json",
            Some(old),
            old_bytes.as_ref(),
            b"our trust record",
            0o644,
            || {
                validations.set(validations.get() + 1);
                if validations.get() == 3 {
                    fs::rename(path.join("record.json"), path.join("moved-new")).unwrap();
                    fs::rename(path.join("outside"), path.join("record.json")).unwrap();
                }
                Ok(())
            },
        );
        assert!(matches!(
            outcome,
            Err(RecordWriteFailure::Uncertain(PublishError::Filesystem(
                FsafeError::IdentityChanged
            )))
        ));
        let backup = root
            .names_at("")
            .unwrap()
            .into_iter()
            .find(|leaf| leaf.starts_with(".noko-publish-file-backup-"))
            .unwrap();
        assert_eq!(
            root.stat_at(&backup).unwrap().info.identity,
            old.info.identity
        );
        assert_eq!(fs::read(path.join(backup)).unwrap(), b"old trust record");
        assert_eq!(
            fs::read(path.join("moved-new")).unwrap(),
            b"our trust record"
        );
        assert_eq!(
            fs::metadata(path.join("record.json")).unwrap().ino(),
            outside
        );
    }
}
