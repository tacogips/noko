//! Checks that must precede construction of any Apple Container mount.
use super::super::blocked;
use crate::{HostPaths, SandboxError, SandboxIpcProfile, ValidatedPolicy};
use std::path::{Path, PathBuf};

fn plugin_roots(policy: &ValidatedPolicy, host: &HostPaths) -> [PathBuf; 3] {
    [
        host.app_root.join("plugins"),
        host.owner_home.join(".noko/plugins"),
        policy.working_dir().join(".noko/plugins"),
    ]
}

pub(super) fn mount_option_valid(path: &Path) -> bool {
    path.to_str().is_some_and(|s| {
        !s.chars()
            .any(|c| matches!(c, ',' | '=' | ':') || c.is_control())
    })
}

#[allow(dead_code)]
pub(super) fn validate(policy: &ValidatedPolicy, host: &HostPaths) -> Result<(), SandboxError> {
    if policy.ipc() == SandboxIpcProfile::PluginIpc {
        return Err(blocked("plugin IPC is unavailable in Apple Container"));
    }
    let plugin_roots = plugin_roots(policy, host);
    for path in policy
        .read_paths()
        .iter()
        .chain(policy.write_paths())
        .chain(policy.credential_paths())
    {
        if plugin_roots.iter().any(|root| path.starts_with(root)) {
            return Err(blocked("Apple Container mount overlaps plugin storage"));
        }
        if !mount_option_valid(path) || !super::super::command::valid_destination(path) {
            return Err(blocked("invalid Apple Container mount"));
        }
    }
    Ok(())
}

/// A staged mount and the source pin that must survive the child lifecycle.
#[allow(dead_code)]
pub(super) struct StagedMount {
    pub source: std::path::PathBuf,
    pub target: std::path::PathBuf,
    pub readonly: bool,
    pub pin: std::os::fd::OwnedFd,
    pub identity: noko_fsafe::Identity,
    pub shadow_targets: Vec<ShadowTarget>,
    created: Vec<PathBuf>,
}

pub(super) struct ShadowTarget {
    base: PathBuf,
    relative: PathBuf,
    pin: std::os::fd::OwnedFd,
    identity: noko_fsafe::Identity,
    expected_children: Option<Vec<std::ffi::OsString>>,
    inventory: Vec<InventoryEntry>,
    mtime: (i64, i64),
    ctime: (i64, i64),
    mode: u32,
    uid: u32,
}

#[derive(PartialEq, Eq, PartialOrd, Ord)]
struct InventoryEntry {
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
fn inventory(root: &impl std::os::fd::AsFd) -> Option<Vec<InventoryEntry>> {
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

    pub(super) fn same_device(&self, expected: u64) -> std::io::Result<bool> {
        self.same_device_with(expected, &|fd| {
            rustix::fs::fstat(fd)
                .map(|stat| stat.st_dev as u64)
                .map_err(std::io::Error::from)
        })
    }

    pub(super) fn created(&self) -> bool {
        self.expected_children.is_some()
    }

    pub(super) fn key(&self) -> (&Path, &Path) {
        (&self.base, &self.relative)
    }
    pub(super) fn quarantine(&self, destination: &noko_fsafe::Root) -> std::io::Result<()> {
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

    pub(super) fn unchanged(&self) -> bool {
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
fn ensure_shadow_target(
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

#[allow(dead_code)]
pub(super) fn prepare(
    policy: &ValidatedPolicy,
    host: &HostPaths,
    attempt: &mut super::custody::AttemptCustody,
) -> Result<Vec<StagedMount>, SandboxError> {
    use super::custody::RecoveryEntry;
    use rustix::fs::{CloneFlags, Mode, OFlags, fclonefileat, open};
    use std::os::unix::fs::MetadataExt;
    validate(policy, host)?;
    attempt
        .stage
        .mkdir_at("ro", 0o700)
        .map_err(|_| blocked("Apple Container staging is unavailable"))?;
    let ro = attempt
        .stage
        .open_dir("ro")
        .map_err(|_| blocked("Apple Container staging is unavailable"))?;
    let mut staged = Vec::new();
    let mut entries = Vec::new();
    for (index, mount) in super::super::command::mounts(policy)?
        .into_iter()
        .enumerate()
    {
        let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK;
        let pin = open(&mount.path, flags, Mode::empty())
            .map_err(|_| blocked("Apple Container mount is unavailable"))?;
        let file = std::fs::File::from(pin);
        let metadata = file
            .metadata()
            .map_err(|_| blocked("Apple Container mount is unavailable"))?;
        if metadata.dev() != mount.identity.dev || metadata.ino() != mount.identity.ino {
            return Err(blocked("Apple Container mount changed since admission"));
        }
        let mut created = Vec::new();
        let source = if mount.readonly {
            if metadata.is_file()
                && metadata.mode() & 0o111 != 0
                && mount
                    .path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .is_some_and(|s| s.starts_with("noko-"))
            {
                return Err(blocked(
                    "Apple Container read mount contains a forbidden executable",
                ));
            }
            if metadata.len() > 1024 * 1024 * 1024 {
                return Err(blocked("Apple Container read mount is too large"));
            }
            let leaf = index.to_string();
            // Cloning is descriptor-bound. If it is unavailable we fail closed;
            // the existing copy primitive has no enforceable byte bound.
            fclonefileat(&file, &ro, &leaf, CloneFlags::empty())
                .map_err(|_| blocked("Apple Container read mount cannot be cloned safely"))?;
            let cloned = ro
                .stat_at(&leaf)
                .map_err(|_| blocked("Apple Container staging is unavailable"))?
                .info;
            if cloned.kind == noko_fsafe::FileKind::Directory {
                let tree = ro
                    .open_dir(&leaf)
                    .map_err(|_| blocked("Apple Container staging is unavailable"))?;
                let inventory = tree
                    .inventory_bounded(100_000)
                    .map_err(|_| blocked("Apple Container read mount cannot be inventoried"))?
                    .ok_or_else(|| blocked("Apple Container read mount is too large"))?;
                let mut size = 0u64;
                for entry in inventory {
                    if !matches!(
                        entry.info.kind,
                        noko_fsafe::FileKind::Directory | noko_fsafe::FileKind::Regular
                    ) || (entry.info.kind == noko_fsafe::FileKind::Regular
                        && entry.info.mode & 0o111 != 0
                        && std::path::Path::new(&entry.path)
                            .file_name()
                            .and_then(|s| s.to_str())
                            .is_some_and(|s| s.starts_with("noko-")))
                    {
                        return Err(blocked(
                            "Apple Container read mount contains a forbidden entry",
                        ));
                    }
                    size = size.saturating_add(entry.info.size);
                    if size > 1024 * 1024 * 1024 {
                        return Err(blocked("Apple Container read mount is too large"));
                    }
                }
            } else if cloned.kind != noko_fsafe::FileKind::Regular {
                return Err(blocked(
                    "Apple Container read mount contains a forbidden entry",
                ));
            }
            if cloned.kind == noko_fsafe::FileKind::Directory {
                let clone_path = ro
                    .stable_path()
                    .map_err(|_| blocked("Apple Container staging is unavailable"))?
                    .join(&leaf);
                let clone_fd = open(
                    &clone_path,
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                    Mode::empty(),
                )
                .map_err(|_| blocked("Apple Container staging is unavailable"))?;
                for root in plugin_roots(policy, host) {
                    if let Ok(relative) = root.strip_prefix(&mount.path) {
                        created.extend(ensure_shadow_target(&clone_fd, relative)?);
                    }
                }
            }
            ro.seal_execution_readonly(&leaf)
                .map_err(|_| blocked("Apple Container read mount cannot be sealed"))?;
            ro.stable_path()
                .map_err(|_| blocked("Apple Container staging is unavailable"))?
                .join(leaf)
        } else {
            if !metadata.is_dir()
                || metadata.uid() != noko_fsafe::current_euid()
                || metadata.mode() & 0o022 != 0
            {
                return Err(blocked("Apple Container writable mount is unsafe"));
            }
            for root in plugin_roots(policy, host) {
                if let Ok(relative) = root.strip_prefix(&mount.path) {
                    created.extend(ensure_shadow_target(&file, relative)?);
                }
            }
            mount.path.clone()
        };
        if !mount_option_valid(&source) {
            return Err(blocked("invalid Apple Container mount"));
        }
        entries.push(RecoveryEntry {
            kind: if mount.readonly { "clone" } else { "bind" }.into(),
            guest: mount.path.to_string_lossy().into_owned(),
            source: source.to_string_lossy().into_owned(),
            dev: mount.identity.dev,
            ino: mount.identity.ino,
        });
        staged.push(StagedMount {
            source,
            target: mount.path,
            readonly: mount.readonly,
            pin: file.into(),
            identity: mount.identity,
            shadow_targets: Vec::new(),
            created,
        });
    }
    // D24 architect decision: create missing protected directories with no-follow
    // descriptor-relative operations, then shadow them exactly like existing ones.
    // Newly created directories must remain empty and mutations are quarantined.
    // Empty 0700 directories created here remain if staging fails before launch.
    // D24: an ancestor mount is allowed only when every protected subtree it
    // contains is covered by an empty, read-only mount at that exact guest path.
    // Parent mounts precede their shadows in the launch argv. Target identities
    // are checked before and after execution; a guest rename between checks
    // remains a residual risk because the engine resolves paths in the guest.
    let mut shadows: Vec<_> = plugin_roots(policy, host)
        .into_iter()
        .filter(|root| staged.iter().any(|mount| root.starts_with(&mount.target)))
        .collect();
    shadows.sort();
    shadows.dedup();
    for (index, target) in shadows.into_iter().enumerate() {
        // Pin the real directories created above. Symlinks could redirect the
        // guest shadow away from D24 data, so every walk remains NOFOLLOW.
        let mut shadow_targets = Vec::new();
        for mount in staged
            .iter()
            .filter(|mount| target.starts_with(&mount.target))
        {
            let relative = target
                .strip_prefix(&mount.target)
                .map_err(|_| blocked("invalid Apple Container shadow target"))?;
            let mut dir = open(
                &mount.source,
                OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(|_| blocked("Apple Container shadow target is unavailable"))?;
            for part in relative.components() {
                let std::path::Component::Normal(name) = part else {
                    return Err(blocked("invalid Apple Container shadow target"));
                };
                dir = rustix::fs::openat(
                    &dir,
                    name,
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                    Mode::empty(),
                )
                .map_err(|_| blocked("Apple Container shadow target is unavailable"))?;
            }
            let file = std::fs::File::from(dir);
            let info = file
                .metadata()
                .map_err(|_| blocked("Apple Container shadow target is unavailable"))?;
            shadow_targets.push(ShadowTarget {
                base: mount.source.clone(),
                relative: relative.to_path_buf(),
                pin: file
                    .try_clone()
                    .map_err(|_| blocked("Apple Container shadow target is unavailable"))?
                    .into(),
                identity: noko_fsafe::Identity {
                    dev: info.dev(),
                    ino: info.ino(),
                },
                inventory: inventory(&file).ok_or_else(|| {
                    blocked("Apple Container protected directory cannot be inventoried")
                })?,
                expected_children: None,
                mtime: (info.mtime(), info.mtime_nsec()),
                ctime: (info.ctime(), info.ctime_nsec()),
                mode: info.mode(),
                uid: info.uid(),
            });
        }
        if !mount_option_valid(&target) || !super::super::command::valid_destination(&target) {
            return Err(blocked("invalid Apple Container shadow mount"));
        }
        let leaf = format!("shadow-{index}");
        attempt
            .stage
            .mkdir_at(&leaf, 0o700)
            .map_err(|_| blocked("Apple Container shadow is unavailable"))?;
        attempt
            .stage
            .seal_execution_readonly(&leaf)
            .map_err(|_| blocked("Apple Container shadow cannot be sealed"))?;
        let source = attempt
            .stage
            .stable_path()
            .map_err(|_| blocked("Apple Container shadow is unavailable"))?
            .join(&leaf);
        if !mount_option_valid(&source) {
            return Err(blocked("invalid Apple Container shadow mount"));
        }
        let pin = open(
            &source,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|_| blocked("Apple Container shadow is unavailable"))?;
        let metadata = std::fs::File::from(pin);
        let info = metadata
            .metadata()
            .map_err(|_| blocked("Apple Container shadow is unavailable"))?;
        let identity = noko_fsafe::Identity {
            dev: info.dev(),
            ino: info.ino(),
        };
        entries.push(RecoveryEntry {
            kind: "clone".into(),
            guest: target.to_string_lossy().into_owned(),
            source: source.to_string_lossy().into_owned(),
            dev: identity.dev,
            ino: identity.ino,
        });
        staged.push(StagedMount {
            source,
            target,
            readonly: true,
            pin: metadata.into(),
            identity,
            shadow_targets,
            created: Vec::new(),
        });
    }
    // Track every directory created while walking a protected path, including
    // intermediate directories. Their only permitted children are directories
    // created by this same staging operation.
    for mount in &mut staged {
        for relative in &mount.created {
            let mut dir = open(
                &mount.source,
                OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(|_| blocked("Apple Container shadow target is unavailable"))?;
            for part in relative.components() {
                let std::path::Component::Normal(name) = part else {
                    return Err(blocked("invalid Apple Container shadow target"));
                };
                dir = rustix::fs::openat(
                    &dir,
                    name,
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                    Mode::empty(),
                )
                .map_err(|_| blocked("Apple Container shadow target is unavailable"))?;
            }
            let file = std::fs::File::from(dir);
            let info = file
                .metadata()
                .map_err(|_| blocked("Apple Container shadow target is unavailable"))?;
            let mut children: Vec<_> = mount
                .created
                .iter()
                .filter_map(|path| {
                    (path.parent() == Some(relative.as_path()))
                        .then(|| path.file_name().map(|s| s.to_os_string()))
                        .flatten()
                })
                .collect();
            children.sort();
            children.dedup();
            mount.shadow_targets.push(ShadowTarget {
                base: mount.source.clone(),
                relative: relative.clone(),
                pin: file
                    .try_clone()
                    .map_err(|_| blocked("Apple Container shadow target is unavailable"))?
                    .into(),
                identity: noko_fsafe::Identity {
                    dev: info.dev(),
                    ino: info.ino(),
                },
                inventory: inventory(&file).ok_or_else(|| {
                    blocked("Apple Container protected directory cannot be inventoried")
                })?,
                expected_children: Some(children),
                mtime: (info.mtime(), info.mtime_nsec()),
                ctime: (info.ctime(), info.ctime_nsec()),
                mode: info.mode(),
                uid: info.uid(),
            });
        }
    }
    staged.sort_by(|a, b| a.target.cmp(&b.target));
    attempt
        .set_state("staged", entries)
        .map_err(|_| blocked("Apple Container custody record could not be written"))?;
    Ok(staged)
}

#[cfg(test)]
mod inventory_tests {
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
}
