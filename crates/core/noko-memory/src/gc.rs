//! Garbage collection through a confined, identity-checking filesystem boundary.
use crate::retention::{EntryKind, RetentionPlan};
use noko_clock::Clock;
use std::path::Path;

/// Observed filesystem identity, obtained without following links.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct EntryIdentity {
    pub kind: EntryKind,
    pub device: u64,
    pub inode: u64,
}

/// Filesystem boundary anchored to a pinned root.
///
/// Implementations must resolve only relative paths without following symbolic links.
/// `remove_if_identity` must revalidate immediately before removal; directories
/// must be removed without following links outside the root.
pub trait PinnedRoot {
    type Error;
    fn identity(&self, path: &Path) -> Result<Option<EntryIdentity>, Self::Error>;
    fn remove_if_identity(&self, path: &Path, expected: EntryIdentity)
    -> Result<bool, Self::Error>;
}

/// Collection totals; changed or not-yet-eligible entries are skipped.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct GcReport {
    pub removed: usize,
    pub skipped: usize,
    pub bytes_removed: u64,
}

/// Delete eligible candidates after no-follow identity checks at the pinned root.
pub fn collect_garbage<R: PinnedRoot>(
    root: &R,
    clock: &dyn Clock,
    plan: &RetentionPlan,
) -> Result<GcReport, R::Error> {
    let now = clock.now();
    let mut report = GcReport::default();
    for candidate in &plan.candidates {
        let path = &candidate.entry.path;
        if candidate.not_before > now
            || path.as_os_str().is_empty()
            || path.is_absolute()
            || path
                .components()
                .any(|component| !matches!(component, std::path::Component::Normal(_)))
        {
            report.skipped += 1;
            continue;
        }
        let expected = EntryIdentity {
            kind: candidate.entry.kind,
            device: candidate.entry.device,
            inode: candidate.entry.inode,
        };
        if root.identity(path)? == Some(expected) && root.remove_if_identity(path, expected)? {
            report.removed += 1;
            report.bytes_removed = report.bytes_removed.saturating_add(candidate.entry.bytes);
        } else {
            report.skipped += 1;
        }
    }
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::retention::{Candidate, LogEntry};
    use chrono::{TimeZone, Utc};
    use std::convert::Infallible;

    struct Root {
        identity: Option<EntryIdentity>,
        remove_result: bool,
    }
    impl PinnedRoot for Root {
        type Error = Infallible;
        fn identity(&self, _: &Path) -> Result<Option<EntryIdentity>, Self::Error> {
            Ok(self.identity)
        }
        fn remove_if_identity(&self, _: &Path, _: EntryIdentity) -> Result<bool, Self::Error> {
            Ok(self.remove_result)
        }
    }
    #[test]
    fn skips_changed_entries_unsafe_paths_and_future_candidates() {
        let now = Utc.timestamp_opt(100, 0).single().unwrap();
        let clock = noko_clock::FakeClock::new(now);
        let entry = LogEntry {
            path: "logs/a".into(),
            kind: EntryKind::File,
            device: 1,
            inode: 2,
            bytes: 8,
            modified_at: now,
        };
        let plan = RetentionPlan {
            candidates: vec![
                Candidate {
                    entry: entry.clone(),
                    not_before: now,
                },
                Candidate {
                    entry: LogEntry {
                        path: "../escape".into(),
                        ..entry.clone()
                    },
                    not_before: now,
                },
                Candidate {
                    entry,
                    not_before: now + chrono::Duration::seconds(1),
                },
            ],
            projected_bytes: 0,
            cap_achieved: true,
        };
        let changed = Root {
            identity: Some(EntryIdentity {
                kind: EntryKind::File,
                device: 1,
                inode: 3,
            }),
            remove_result: true,
        };
        assert_eq!(collect_garbage(&changed, &clock, &plan).unwrap().skipped, 3);
        let swapped_during_remove = Root {
            identity: Some(EntryIdentity {
                kind: EntryKind::File,
                device: 1,
                inode: 2,
            }),
            remove_result: false,
        };
        assert_eq!(
            collect_garbage(&swapped_during_remove, &clock, &plan)
                .unwrap()
                .removed,
            0
        );
        let matching = Root {
            remove_result: true,
            ..swapped_during_remove
        };
        let result = collect_garbage(&matching, &clock, &plan).unwrap();
        assert_eq!(
            (result.removed, result.skipped, result.bytes_removed),
            (1, 2, 8)
        );
    }
}

/// Unix descriptor-relative implementation of the pinned-root boundary.
#[cfg(unix)]
pub struct UnixRoot {
    fd: std::os::fd::OwnedFd,
}

#[cfg(unix)]
impl UnixRoot {
    /// Open an existing root without traversing symlinks.
    pub fn open(path: &Path) -> Result<Self, std::io::Error> {
        use rustix::fs::{self, Mode, OFlags};
        let root = noko_fsafe::Root::open(path, true, None).map_err(std::io::Error::other)?;
        let stable = root.stable_path().map_err(std::io::Error::other)?;
        let fd = fs::open(
            &stable,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        let stat = fs::fstat(&fd)?;
        let identity = root.identity();
        if stat.st_dev as u64 != identity.dev || stat.st_ino as u64 != identity.ino {
            return Err(std::io::Error::other("root identity changed"));
        }
        Ok(Self { fd })
    }

    fn parent(
        &self,
        path: &Path,
    ) -> Result<(std::os::fd::OwnedFd, std::ffi::OsString), std::io::Error> {
        use rustix::fs::{self, Mode, OFlags};
        use std::path::Component;
        let mut components = path.components().peekable();
        let mut fd = rustix::io::fcntl_dupfd_cloexec(&self.fd, 0)?;
        while let Some(component) = components.next() {
            let Component::Normal(name) = component else {
                return Err(std::io::Error::other("invalid relative path"));
            };
            if components.peek().is_none() {
                return Ok((fd, name.to_os_string()));
            }
            fd = fs::openat(
                &fd,
                name,
                OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
            )?;
        }
        Err(std::io::Error::other("empty path"))
    }
}

#[cfg(unix)]
fn inspect_at(
    fd: &impl std::os::fd::AsFd,
    name: &std::ffi::OsStr,
) -> Result<Option<EntryIdentity>, std::io::Error> {
    use rustix::fs::{self, AtFlags, FileType};
    let stat = match fs::statat(fd, name, AtFlags::SYMLINK_NOFOLLOW) {
        Ok(stat) => stat,
        Err(rustix::io::Errno::NOENT) => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    let kind = match FileType::from_raw_mode(stat.st_mode) {
        FileType::RegularFile => EntryKind::File,
        FileType::Directory => EntryKind::Directory,
        _ => return Ok(None),
    };
    Ok(Some(EntryIdentity {
        kind,
        device: stat.st_dev as u64,
        inode: stat.st_ino as u64,
    }))
}

#[cfg(unix)]
fn remove_entry(
    fd: &impl std::os::fd::AsFd,
    name: &std::ffi::OsStr,
    expected: EntryIdentity,
) -> Result<bool, std::io::Error> {
    use rustix::fs::{self, AtFlags, Dir, Mode, OFlags};
    if inspect_at(fd, name)? != Some(expected) {
        return Ok(false);
    }
    if expected.kind == EntryKind::Directory {
        let child = fs::openat(
            fd,
            name,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        let stat = fs::fstat(&child)?;
        if stat.st_dev as u64 != expected.device || stat.st_ino as u64 != expected.inode {
            return Ok(false);
        }
        for item in Dir::read_from(&child)? {
            let item = item?;
            let name = item.file_name();
            if name.to_bytes() == b"." || name.to_bytes() == b".." {
                continue;
            }
            use std::os::unix::ffi::OsStrExt;
            let name = std::ffi::OsStr::from_bytes(name.to_bytes());
            let Some(identity) = inspect_at(&child, name)? else {
                return Ok(false);
            };
            if !remove_entry(&child, name, identity)? {
                return Ok(false);
            }
        }
    }
    if inspect_at(fd, name)? != Some(expected) {
        return Ok(false);
    }
    fs::unlinkat(
        fd,
        name,
        if expected.kind == EntryKind::Directory {
            AtFlags::REMOVEDIR
        } else {
            AtFlags::empty()
        },
    )?;
    Ok(true)
}

#[cfg(unix)]
impl PinnedRoot for UnixRoot {
    type Error = std::io::Error;
    fn identity(&self, path: &Path) -> Result<Option<EntryIdentity>, Self::Error> {
        let (parent, name) = self.parent(path)?;
        inspect_at(&parent, &name)
    }
    fn remove_if_identity(
        &self,
        path: &Path,
        expected: EntryIdentity,
    ) -> Result<bool, Self::Error> {
        let (parent, name) = self.parent(path)?;
        remove_entry(&parent, &name, expected)
    }
}

#[cfg(all(test, unix))]
mod unix_tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn rejects_substitutions_and_removes_directory_contents() {
        let dir = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        std::fs::write(outside.path().join("keep"), b"keep").unwrap();
        std::fs::create_dir(dir.path().join("scratch")).unwrap();
        std::fs::write(dir.path().join("scratch/a"), b"a").unwrap();
        let canonical_root = dir.path().canonicalize().unwrap();
        let root = UnixRoot::open(&canonical_root).unwrap();
        symlink(&canonical_root, outside.path().join("root-link")).unwrap();
        let canonical_outside = outside.path().canonicalize().unwrap();
        assert!(UnixRoot::open(&canonical_outside.join("root-link")).is_err());
        let expected = root.identity(Path::new("scratch/a")).unwrap().unwrap();
        std::fs::rename(dir.path().join("scratch/a"), dir.path().join("scratch/old")).unwrap();
        std::fs::write(dir.path().join("scratch/a"), b"new").unwrap();
        assert!(
            !root
                .remove_if_identity(Path::new("scratch/a"), expected)
                .unwrap()
        );
        std::fs::remove_file(dir.path().join("scratch/a")).unwrap();
        symlink(outside.path().join("keep"), dir.path().join("scratch/a")).unwrap();
        assert!(
            !root
                .remove_if_identity(Path::new("scratch/a"), expected)
                .unwrap()
        );
        assert!(outside.path().join("keep").exists());
        std::fs::remove_file(dir.path().join("scratch/a")).unwrap();
        let directory = root.identity(Path::new("scratch")).unwrap().unwrap();
        assert!(
            root.remove_if_identity(Path::new("scratch"), directory)
                .unwrap()
        );
        assert!(!dir.path().join("scratch").exists());
        symlink(outside.path(), dir.path().join("link")).unwrap();
        assert!(root.identity(Path::new("link/keep")).is_err());
        assert!(outside.path().join("keep").exists());
    }
}
