//! Checks that must precede construction of any Apple Container mount.
use super::super::blocked;
use crate::{HostPaths, SandboxError, ValidatedPolicy, plugin_projection::PluginProjection};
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

#[path = "stage_shadow.rs"]
mod shadow;
use shadow::{ShadowTarget, ensure_shadow_target, inventory};

#[allow(dead_code)]
pub(super) fn prepare(
    policy: &ValidatedPolicy,
    host: &HostPaths,
    attempt: &mut super::custody::AttemptCustody,
    projection: Option<&PluginProjection>,
) -> Result<(Vec<StagedMount>, Option<PluginProjection>), SandboxError> {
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
    let projection = if let Some(projection) = projection {
        let target = &projection.path;
        if target == Path::new("/")
            || !mount_option_valid(target)
            || !super::super::command::valid_destination(target)
            || staged
                .iter()
                .any(|mount| target.starts_with(&mount.target) || mount.target.starts_with(target))
            || plugin_roots(policy, host)
                .iter()
                .any(|root| target.starts_with(root) || root.starts_with(target))
        {
            return Err(blocked("invalid Apple Container plugin projection target"));
        }
        let source = attempt
            .stage
            .stable_path()
            .map_err(|_| blocked("Apple Container staging is unavailable"))?
            .join("plugin-bin");
        if !mount_option_valid(&source) {
            return Err(blocked("invalid Apple Container plugin projection source"));
        }
        let projection = projection.stage_into(&source)?;
        attempt
            .stage
            .seal_execution_readonly("plugin-bin")
            .map_err(|_| blocked("Apple Container plugin projection cannot be sealed"))?;
        let directory = attempt
            .stage
            .open_dir("plugin-bin")
            .map_err(|_| blocked("Apple Container plugin projection is unavailable"))?;
        let mut names = directory
            .names_at("")
            .map_err(|_| blocked("Apple Container plugin projection is unavailable"))?;
        let mut expected = projection
            .mounts
            .iter()
            .map(|mount| {
                mount
                    .destination
                    .file_name()
                    .and_then(|name| name.to_str())
                    .map(str::to_owned)
                    .ok_or_else(|| blocked("invalid Apple Container plugin projection target"))
            })
            .collect::<Result<Vec<_>, _>>()?;
        names.sort();
        expected.sort();
        if names != expected {
            return Err(blocked(
                "Apple Container plugin projection changed during staging",
            ));
        }
        let pin = open(
            &source,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|_| blocked("Apple Container plugin projection is unavailable"))?;
        let file = std::fs::File::from(pin);
        let metadata = file
            .metadata()
            .map_err(|_| blocked("Apple Container plugin projection is unavailable"))?;
        let identity = noko_fsafe::Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        };
        let shadow = ShadowTarget {
            base: attempt
                .stage
                .stable_path()
                .map_err(|_| blocked("Apple Container staging is unavailable"))?,
            relative: PathBuf::from("plugin-bin"),
            pin: file
                .try_clone()
                .map_err(|_| blocked("Apple Container plugin projection is unavailable"))?
                .into(),
            identity,
            inventory: inventory(&file).ok_or_else(|| {
                blocked("Apple Container plugin projection cannot be inventoried")
            })?,
            expected_children: None,
            mtime: (metadata.mtime(), metadata.mtime_nsec()),
            ctime: (metadata.ctime(), metadata.ctime_nsec()),
            mode: metadata.mode(),
            uid: metadata.uid(),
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
            target: target.clone(),
            readonly: true,
            pin: file.into(),
            identity,
            shadow_targets: vec![shadow],
            created: Vec::new(),
        });
        Some(projection)
    } else {
        None
    };
    staged.sort_by(|a, b| a.target.cmp(&b.target));
    attempt
        .set_state("staged", entries)
        .map_err(|_| blocked("Apple Container custody record could not be written"))?;
    Ok((staged, projection))
}
