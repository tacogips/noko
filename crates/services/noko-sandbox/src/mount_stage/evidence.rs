//! Identities captured while the stage and detached mount descriptors are pinned.

use std::{
    fs, io,
    os::{fd::AsFd, unix::fs::MetadataExt},
};

use noko_fsafe::Identity;
use rustix::fs::{AtFlags, StatxFlags, statx};

// Linux STATX_MNT_ID_UNIQUE; rustix does not yet name this bit.
const STATX_MNT_ID_UNIQUE: StatxFlags = StatxFlags::from_bits_retain(0x4000);

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StageObjectEvidence {
    pub(crate) identity: Identity,
    pub(crate) unique_mount_id: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StageEvidence {
    pub(crate) boot_id: String,
    pub(crate) mount_namespace: Identity,
    pub(crate) root_unique_mount_id: u64,
    pub(crate) placeholder: StageObjectEvidence,
    pub(crate) detached: StageObjectEvidence,
}

pub(super) fn unique_mount_id(fd: impl AsFd) -> io::Result<Option<u64>> {
    match statx(fd, "", AtFlags::EMPTY_PATH, STATX_MNT_ID_UNIQUE) {
        Ok(stat) => Ok(unique_from_stat(stat.stx_mask, stat.stx_mnt_id)),
        Err(rustix::io::Errno::NOSYS | rustix::io::Errno::INVAL) => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn unique_from_stat(mask: u32, id: u64) -> Option<u64> {
    StatxFlags::from_bits_retain(mask)
        .contains(STATX_MNT_ID_UNIQUE)
        .then_some(id)
}

pub(super) fn before_attach(
    capture: impl FnOnce() -> io::Result<Option<StageEvidence>>,
    check: impl FnOnce() -> io::Result<()>,
    persist: impl FnOnce(Option<&StageEvidence>) -> io::Result<()>,
) -> io::Result<()> {
    let evidence = capture()?;
    check()?;
    persist(evidence.as_ref())
}

pub(super) fn capture(
    root: impl AsFd,
    placeholder: impl AsFd,
    placeholder_identity: Identity,
    detached: impl AsFd,
    detached_identity: Identity,
) -> io::Result<Option<StageEvidence>> {
    let Some(root_unique_mount_id) = unique_mount_id(root)? else {
        return Ok(None);
    };
    let placeholder_unique = unique_mount_id(placeholder)?.ok_or_else(super::invalid)?;
    let detached_unique = unique_mount_id(detached)?.ok_or_else(super::invalid)?;
    if placeholder_unique != root_unique_mount_id || detached_unique == root_unique_mount_id {
        return Err(super::invalid());
    }
    let (boot_id, mount_namespace) = current_context()?;
    Ok(Some(StageEvidence {
        boot_id,
        mount_namespace,
        root_unique_mount_id,
        placeholder: StageObjectEvidence {
            identity: placeholder_identity,
            unique_mount_id: placeholder_unique,
        },
        detached: StageObjectEvidence {
            identity: detached_identity,
            unique_mount_id: detached_unique,
        },
    }))
}

pub(super) fn current_context() -> io::Result<(String, Identity)> {
    let boot_id = fs::read_to_string("/proc/sys/kernel/random/boot_id")?;
    let boot_id = boot_id.trim_end_matches('\n');
    if !valid_boot_id(boot_id) {
        return Err(super::invalid());
    }
    let namespace = fs::metadata("/proc/self/ns/mnt")?;
    Ok((
        boot_id.to_owned(),
        Identity {
            dev: namespace.dev(),
            ino: namespace.ino(),
        },
    ))
}

fn valid_boot_id(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(index, byte)| {
            if matches!(index, 8 | 13 | 18 | 23) {
                byte == b'-'
            } else {
                byte.is_ascii_hexdigit()
            }
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unique_id_requires_returned_mask() {
        assert_eq!(unique_from_stat(0, 42), None);
        assert_eq!(unique_from_stat(0x4000, 42), Some(42));
        assert_eq!(unique_from_stat(0x1000, 42), None);
    }

    #[test]
    fn pre_attach_orders_checks_and_allows_unsupported_evidence() {
        use std::cell::RefCell;
        let calls = RefCell::new(Vec::new());
        before_attach(
            || {
                calls.borrow_mut().push("capture");
                Ok(None)
            },
            || {
                calls.borrow_mut().push("check");
                Ok(())
            },
            |evidence| {
                assert!(evidence.is_none());
                calls.borrow_mut().push("persist");
                Ok(())
            },
        )
        .unwrap();
        calls.borrow_mut().push("attach");
        assert_eq!(*calls.borrow(), ["capture", "check", "persist", "attach"]);
    }

    #[test]
    fn failed_proof_or_callback_prevents_attachment() {
        use std::cell::Cell;
        for failed_step in 0..3 {
            let attached = Cell::new(false);
            let result = before_attach(
                || {
                    if failed_step == 0 {
                        Err(super::super::invalid())
                    } else {
                        Ok(None)
                    }
                },
                || {
                    if failed_step == 1 {
                        Err(super::super::invalid())
                    } else {
                        Ok(())
                    }
                },
                |_| {
                    if failed_step == 2 {
                        Err(super::super::invalid())
                    } else {
                        Ok(())
                    }
                },
            )
            .map(|()| attached.set(true));
            assert!(result.is_err());
            assert!(!attached.get());
        }
    }

    #[test]
    fn boot_id_requires_uuid_shape() {
        assert!(valid_boot_id("12345678-1234-1234-1234-123456789abc"));
        assert!(!valid_boot_id("12345678-1234-1234-1234-123456789abz"));
        assert!(!valid_boot_id("12345678-1234-1234-1234-123456789abc\n"));
    }
}
