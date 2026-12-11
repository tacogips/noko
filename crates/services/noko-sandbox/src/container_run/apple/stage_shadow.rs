use super::super::super::blocked;
use crate::SandboxError;
use std::path::{Path, PathBuf};

pub(in super::super) struct ShadowTarget {
    pub(super) base: PathBuf,
    pub(super) relative: PathBuf,
    pub(super) pin: std::os::fd::OwnedFd,
    pub(super) identity: noko_fsafe::Identity,
    pub(super) expected_children: Option<Vec<std::ffi::OsString>>,
    pub(super) inventory: Vec<InventoryEntry>,
    pub(super) mtime: (i64, i64),
    pub(super) ctime: (i64, i64),
    pub(super) mode: u32,
    pub(super) uid: u32,
}

#[derive(PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct InventoryEntry {
    path: Vec<u8>,
    dev: u64,
    ino: u64,
    mode: u32,
    uid: u32,
    gid: u32,
    size: i64,
    mtime: i64,
    mtime_nsec: i64,
    ctime: i64,
    ctime_nsec: i64,
}

// Inventory every descendant without following links. Metadata includes ctime,
// which changes on content writes even when the original mtime is restored.
// Any race, unreadable directory, or resource bound breach fails closed.
pub(super) fn inventory(root: &impl std::os::fd::AsFd) -> Option<Vec<InventoryEntry>> {
    fn walk(
        dir: &impl std::os::fd::AsFd,
        prefix: &[u8],
        depth: usize,
        out: &mut Vec<InventoryEntry>,
    ) -> Option<()> {
        use rustix::fs::{AtFlags, Dir, FileType, Mode, OFlags, fstat, openat, statat};
        if depth > 128 {
            return None;
        }
        for entry in Dir::read_from(dir).ok()? {
            let entry = entry.ok()?;
            let name = entry.file_name();
            let bytes = name.to_bytes();
            if bytes == b"." || bytes == b".." {
                continue;
            }
            if out.len() >= 100_000 {
                return None;
            }
            let stat = statat(dir, name, AtFlags::SYMLINK_NOFOLLOW).ok()?;
            let mut path = prefix.to_vec();
            path.extend_from_slice(bytes);
            out.push(InventoryEntry {
                path: path.clone(),
                dev: stat.st_dev as u64,
                ino: stat.st_ino as u64,
                mode: stat.st_mode as u32,
                uid: stat.st_uid,
                gid: stat.st_gid,
                size: stat.st_size,
                mtime: stat.st_mtime,
                mtime_nsec: stat.st_mtime_nsec,
                ctime: stat.st_ctime,
                ctime_nsec: stat.st_ctime_nsec,
            });
            if FileType::from_raw_mode(stat.st_mode) == FileType::Directory {
                let child = openat(
                    dir,
                    name,
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                    Mode::empty(),
                )
                .ok()?;
                let pinned = fstat(&child).ok()?;
                if pinned.st_dev != stat.st_dev || pinned.st_ino != stat.st_ino {
                    return None;
                }
                path.push(b'/');
                walk(&child, &path, depth + 1, out)?;
            }
        }
        Some(())
    }
    let mut entries = Vec::new();
    walk(root, b"", 0, &mut entries)?;
    entries.sort_unstable();
    Some(entries)
}

impl ShadowTarget {
    fn same_device_with(
        &self,
        expected: u64,
        device: &impl Fn(&std::os::fd::OwnedFd) -> std::io::Result<u64>,
    ) -> std::io::Result<bool> {
        use rustix::fs::{Mode, OFlags, open, openat};
        let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let mut dir = open(&self.base, flags, Mode::empty()).map_err(std::io::Error::from)?;
        if device(&dir)? != expected {
            return Ok(false);
        }
        for component in self.relative.components() {
            let std::path::Component::Normal(name) = component else {
                return Ok(false);
            };
            dir = openat(&dir, name, flags, Mode::empty()).map_err(std::io::Error::from)?;
            if device(&dir)? != expected {
                return Ok(false);
            }
        }
        Ok(self.inventory.iter().all(|entry| entry.dev == expected))
    }

    pub(in super::super) fn same_device(&self, expected: u64) -> std::io::Result<bool> {
        self.same_device_with(expected, &|fd| {
            rustix::fs::fstat(fd)
                .map(|stat| stat.st_dev as u64)
                .map_err(std::io::Error::from)
        })
    }

    pub(in super::super) fn created(&self) -> bool {
        self.expected_children.is_some()
    }

    pub(in super::super) fn key(&self) -> (&Path, &Path) {
        (&self.base, &self.relative)
    }
    pub(in super::super) fn quarantine(
        &self,
        destination: &noko_fsafe::Root,
    ) -> std::io::Result<()> {
        use rustix::fs::{Mode, OFlags, open, openat, renameat};
        let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let mut dir = open(&self.base, flags, Mode::empty()).map_err(std::io::Error::from)?;
        let leaf = self
            .relative
            .file_name()
            .ok_or_else(|| std::io::Error::other("invalid quarantine target"))?;
        for part in self
            .relative
            .parent()
            .into_iter()
            .flat_map(Path::components)
        {
            let std::path::Component::Normal(name) = part else {
                return Err(std::io::Error::other("invalid quarantine target"));
            };
            dir = openat(&dir, name, flags, Mode::empty()).map_err(std::io::Error::from)?;
        }
        // Preserve pre-existing objects: host modifications cannot be attributed
        // to the guest. Quarantine additions and replacements and fail closed.
        let current = rustix::fs::statat(&dir, leaf, rustix::fs::AtFlags::SYMLINK_NOFOLLOW)
            .map_err(std::io::Error::from)?;
        if self.expected_children.is_some()
            || current.st_dev as u64 != self.identity.dev
            || current.st_ino as u64 != self.identity.ino
        {
            return renameat(&dir, leaf, destination, "entry").map_err(std::io::Error::from);
        }
        let current = inventory(&self.pin)
            .ok_or_else(|| std::io::Error::other("cannot inventory quarantine target"))?;
        let mut moved: Vec<Vec<u8>> = Vec::new();
        for entry in &current {
            if moved
                .iter()
                .any(|path| entry.path.starts_with(&[path.as_slice(), b"/"].concat()))
            {
                continue;
            }
            if self
                .inventory
                .iter()
                .any(|old| old.path == entry.path && old.dev == entry.dev && old.ino == entry.ino)
            {
                continue;
            }
            use std::os::unix::ffi::OsStrExt;
            let path = Path::new(std::ffi::OsStr::from_bytes(&entry.path));
            let mut parent = self.pin.try_clone()?;
            for component in path.parent().into_iter().flat_map(Path::components) {
                let std::path::Component::Normal(name) = component else {
                    return Err(std::io::Error::other("invalid inventory path"));
                };
                parent =
                    openat(&parent, name, flags, Mode::empty()).map_err(std::io::Error::from)?;
            }
            let name = path
                .file_name()
                .ok_or_else(|| std::io::Error::other("invalid inventory path"))?;
            renameat(&parent, name, destination, format!("entry-{}", moved.len()))
                .map_err(std::io::Error::from)?;
            moved.push(entry.path.clone());
        }
        Ok(())
    }

    pub(in super::super) fn unchanged(&self) -> bool {
        use rustix::fs::{Mode, OFlags, open, openat};
        use std::os::unix::fs::MetadataExt;
        let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let Ok(mut dir) = open(&self.base, flags, Mode::empty()) else {
            return false;
        };
        for part in self.relative.components() {
            let std::path::Component::Normal(name) = part else {
                return false;
            };
            let Ok(next) = openat(&dir, name, flags, Mode::empty()) else {
                return false;
            };
            dir = next;
        }
        let Ok(actual) = std::fs::File::from(dir).metadata() else {
            return false;
        };
        let Ok(pin) = self.pin.try_clone() else {
            return false;
        };
        let Ok(pinned) = std::fs::File::from(pin).metadata() else {
            return false;
        };
        if let Some(expected) = &self.expected_children {
            let Ok(entries) = rustix::fs::Dir::read_from(&self.pin) else {
                return false;
            };
            let mut names = Vec::new();
            for entry in entries {
                let Ok(entry) = entry else {
                    return false;
                };
                use std::os::unix::ffi::OsStringExt;
                let name = entry.file_name().to_bytes();
                if name != b"." && name != b".." {
                    names.push(std::ffi::OsString::from_vec(name.to_vec()));
                }
            }
            names.sort();
            if &names != expected {
                return false;
            }
        }
        inventory(&self.pin).is_some_and(|entries| entries == self.inventory)
            && (actual.mtime(), actual.mtime_nsec()) == self.mtime
            && (actual.ctime(), actual.ctime_nsec()) == self.ctime
            && actual.mode() == self.mode
            && actual.uid() == self.uid
            && actual.dev() == self.identity.dev
            && actual.ino() == self.identity.ino
            && pinned.dev() == self.identity.dev
            && pinned.ino() == self.identity.ino
    }
}

// Create only missing components relative to a pinned mount source. Never follow
// a symlink, including when another process creates a component concurrently.
pub(super) fn ensure_shadow_target(
    base: &impl std::os::fd::AsFd,
    relative: &Path,
) -> Result<Vec<PathBuf>, SandboxError> {
    use rustix::fs::{Mode, OFlags, mkdirat, openat};
    use std::os::unix::fs::MetadataExt;
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let mut dir = rustix::io::dup(base)
        .map_err(|_| blocked("Apple Container shadow target is unavailable"))?;
    let mut created_paths = Vec::new();
    let mut current = PathBuf::new();
    for part in relative.components() {
        let std::path::Component::Normal(name) = part else {
            return Err(blocked("invalid Apple Container shadow target"));
        };
        current.push(name);
        let mut created = false;
        let next = match openat(&dir, name, flags, Mode::empty()) {
            Ok(next) => next,
            Err(rustix::io::Errno::NOENT) => {
                match mkdirat(&dir, name, Mode::from_raw_mode(0o700)) {
                    Ok(()) => created = true,
                    Err(rustix::io::Errno::EXIST) => {}
                    Err(_) => return Err(blocked("Apple Container shadow target is unavailable")),
                }
                openat(&dir, name, flags, Mode::empty())
                    .map_err(|_| blocked("Apple Container shadow target is unavailable"))?
            }
            Err(_) => return Err(blocked("Apple Container shadow target is unavailable")),
        };
        if created {
            created_paths.push(current.clone());
            let info = std::fs::File::from(
                next.try_clone()
                    .map_err(|_| blocked("Apple Container shadow target is unavailable"))?,
            )
            .metadata()
            .map_err(|_| blocked("Apple Container shadow target is unavailable"))?;
            if info.uid() != noko_fsafe::current_euid() || info.mode() & 0o777 != 0o700 {
                return Err(blocked("Apple Container shadow target is unsafe"));
            }
        }
        dir = next;
    }
    Ok(created_paths)
}

#[cfg(test)]
#[path = "stage_tests.rs"]
mod inventory_tests;
