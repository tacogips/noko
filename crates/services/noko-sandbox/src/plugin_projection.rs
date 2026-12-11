//! Token-free selection and identity binding for projected plugin binaries.
//!
//! Callers must mount only these individual files into an otherwise empty
//! directory and call `revalidate` immediately before every backend spawn.

use crate::SandboxError;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
    io::Read,
    path::{Path, PathBuf},
};

/// Candidate supplied by the trusted plugin catalog.
#[derive(Debug, Clone)]
pub struct PluginExecutable {
    pub name: String,
    pub path: PathBuf,
    /// Ordered tier rank, with lower ranks representing less authority.
    pub tier: u32,
}

/// Both allow sets must contain a name; either deny set excludes it.
#[derive(Debug, Clone)]
pub struct PluginProjectionPolicy {
    pub environment_allow: BTreeSet<String>,
    pub node_allow: BTreeSet<String>,
    pub environment_deny: BTreeSet<String>,
    pub node_deny: BTreeSet<String>,
    pub max_tier: u32,
}

/// One canonical source and its guest destination, bound to its bytes and inode.
#[derive(Debug, Clone)]
pub struct ProjectedPlugin {
    pub source: PathBuf,
    pub destination: PathBuf,
    pub dev: u64,
    pub ino: u64,
    pub sha256: [u8; 32],
    original: Option<(PathBuf, u64, u64, [u8; 32])>,
}

/// Exact mounts and PATH component to apply to a fresh, empty guest directory.
#[derive(Debug, Clone)]
pub struct PluginProjection {
    pub mounts: Vec<ProjectedPlugin>,
    pub path: PathBuf,
}

#[cfg(unix)]
fn identity(path: &Path) -> Result<(u64, u64, [u8; 32]), SandboxError> {
    use rustix::fs::{Mode, OFlags, open};
    use std::os::unix::fs::MetadataExt;
    let fail = || SandboxError::PolicyBlocked("plugin executable is unavailable or changed");
    let fd = open(
        path,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
        Mode::empty(),
    )
    .map_err(|_| fail())?;
    let mut file = std::fs::File::from(fd);
    let before = file.metadata().map_err(|_| fail())?;
    if !before.is_file()
        || before.mode() & 0o111 == 0
        || before.mode() & 0o6022 != 0
        || ![0, noko_fsafe::current_euid()].contains(&before.uid())
    {
        return Err(fail());
    }
    let mut hasher = Sha256::new();
    let mut buffer = [0; 16384];
    loop {
        let n = file.read(&mut buffer).map_err(|_| fail())?;
        if n == 0 {
            break;
        }
        hasher.update(&buffer[..n]);
    }
    let after = file.metadata().map_err(|_| fail())?;
    if (
        before.dev(),
        before.ino(),
        before.len(),
        before.mtime(),
        before.mtime_nsec(),
        before.ctime(),
        before.ctime_nsec(),
        before.mode(),
        before.uid(),
    ) != (
        after.dev(),
        after.ino(),
        after.len(),
        after.mtime(),
        after.mtime_nsec(),
        after.ctime(),
        after.ctime_nsec(),
        after.mode(),
        after.uid(),
    ) {
        return Err(fail());
    }
    Ok((after.dev(), after.ino(), hasher.finalize().into()))
}

/// Resolve allowed executables without mounting any plugin root.
#[cfg(unix)]
pub fn resolve_plugin_projection(
    policy: &PluginProjectionPolicy,
    candidates: &[PluginExecutable],
    guest_bin: &Path,
) -> Result<PluginProjection, SandboxError> {
    let fail = || SandboxError::PolicyBlocked("invalid plugin projection");
    if !guest_bin.is_absolute()
        || guest_bin.components().any(|c| {
            matches!(
                c,
                std::path::Component::ParentDir | std::path::Component::CurDir
            )
        })
    {
        return Err(fail());
    }
    let mut mounts = Vec::new();
    let mut names = BTreeSet::new();
    for candidate in candidates {
        let name = &candidate.name;
        if !name.starts_with("noko-")
            || name.len() == "noko-".len()
            || !name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
            || !names.insert(name.clone())
        {
            return Err(fail());
        }
        if !policy.environment_allow.contains(name)
            || !policy.node_allow.contains(name)
            || policy.environment_deny.contains(name)
            || policy.node_deny.contains(name)
            || candidate.tier > policy.max_tier
        {
            continue;
        }
        if std::fs::symlink_metadata(&candidate.path)
            .map_err(|_| fail())?
            .file_type()
            .is_symlink()
        {
            return Err(fail());
        }
        let source = candidate.path.canonicalize().map_err(|_| fail())?;
        let (dev, ino, sha256) = identity(&source)?;
        mounts.push(ProjectedPlugin {
            source,
            destination: guest_bin.join(name),
            dev,
            ino,
            sha256,
            original: None,
        });
    }
    Ok(PluginProjection {
        mounts,
        path: guest_bin.to_owned(),
    })
}

impl PluginProjection {
    /// Copy selected executables into a newly created private custody directory.
    /// The caller owns the directory's lifetime and must not reuse its path.
    #[cfg(unix)]
    pub fn stage_into(&self, directory: &Path) -> Result<Self, SandboxError> {
        use rustix::fs::{Mode, OFlags, open};
        use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
        let fail = || SandboxError::PolicyBlocked("plugin executable is unavailable or changed");
        std::fs::DirBuilder::new()
            .mode(0o700)
            .create(directory)
            .map_err(|_| fail())?;
        let result = (|| {
            let mut mounts = Vec::with_capacity(self.mounts.len());
            self.revalidate()?;
            for mount in &self.mounts {
                if mount.original.is_some() {
                    return Err(fail());
                }
                let name = mount.destination.file_name().ok_or_else(fail)?;
                let target = directory.join(name);
                // create_new prevents replacing an existing destination; the directory is private.
                let fd = open(
                    &mount.source,
                    OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
                    Mode::empty(),
                )
                .map_err(|_| fail())?;
                let mut input = std::fs::File::from(fd);
                let metadata = input.metadata().map_err(|_| fail())?;
                if !metadata.is_file() || (metadata.dev(), metadata.ino()) != (mount.dev, mount.ino)
                {
                    return Err(fail());
                }
                let mut output = std::fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&target)
                    .map_err(|_| fail())?;
                std::io::copy(&mut input, &mut output).map_err(|_| fail())?;
                output
                    .set_permissions(std::fs::Permissions::from_mode(0o500))
                    .map_err(|_| fail())?;
                let (dev, ino, sha256) = identity(&target)?;
                if sha256 != mount.sha256 {
                    return Err(fail());
                }
                mounts.push(ProjectedPlugin {
                    source: target,
                    destination: mount.destination.clone(),
                    dev,
                    ino,
                    sha256,
                    original: Some((mount.source.clone(), mount.dev, mount.ino, mount.sha256)),
                });
            }
            self.revalidate()?;
            Ok(Self {
                mounts,
                path: self.path.clone(),
            })
        })();
        if result.is_err() {
            let _ = std::fs::remove_dir_all(directory);
        }
        result
    }

    /// Fail closed if a source inode or its contents changed since selection.
    #[cfg(unix)]
    pub fn revalidate(&self) -> Result<(), SandboxError> {
        for mount in &self.mounts {
            if let Some((source, dev, ino, sha256)) = &mount.original
                && identity(source)? != (*dev, *ino, *sha256)
            {
                return Err(SandboxError::PolicyBlocked(
                    "plugin executable is unavailable or changed",
                ));
            }
            if identity(&mount.source)? != (mount.dev, mount.ino, mount.sha256) {
                return Err(SandboxError::PolicyBlocked(
                    "plugin executable is unavailable or changed",
                ));
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn plugin_projection_filters_and_detects_identity_drift() {
        let temp = tempfile::tempdir().unwrap();
        let source = temp.path().join("allowed");
        std::fs::write(&source, b"first").unwrap();
        std::fs::set_permissions(&source, std::fs::Permissions::from_mode(0o755)).unwrap();
        let allowed = "noko-allowed".to_owned();
        let denied = "noko-denied".to_owned();
        let policy = PluginProjectionPolicy {
            environment_allow: [allowed.clone(), denied.clone()].into(),
            node_allow: [allowed.clone(), denied.clone()].into(),
            environment_deny: [denied.clone()].into(),
            node_deny: BTreeSet::new(),
            max_tier: 1,
        };
        let candidates = [
            PluginExecutable {
                name: allowed,
                path: source.clone(),
                tier: 1,
            },
            PluginExecutable {
                name: denied,
                path: temp.path().join("missing"),
                tier: 0,
            },
        ];
        let projection =
            resolve_plugin_projection(&policy, &candidates, Path::new("/plugin-bin")).unwrap();
        assert_eq!(projection.mounts.len(), 1);
        assert_eq!(
            projection.mounts[0].destination,
            Path::new("/plugin-bin/noko-allowed")
        );
        projection.revalidate().unwrap();
        std::fs::write(&source, b"other").unwrap();
        assert!(projection.revalidate().is_err());
    }
    fn fixture() -> (tempfile::TempDir, PluginProjectionPolicy, PluginExecutable) {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("source");
        std::fs::write(&path, b"binary").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        let name = "noko-example".to_string();
        let policy = PluginProjectionPolicy {
            environment_allow: [name.clone()].into(),
            node_allow: [name.clone()].into(),
            environment_deny: BTreeSet::new(),
            node_deny: BTreeSet::new(),
            max_tier: 1,
        };
        (
            temp,
            policy,
            PluginExecutable {
                name,
                path,
                tier: 1,
            },
        )
    }

    #[test]
    fn plugin_projection_policy_filters_all_authority_boundaries() {
        let (_temp, policy, candidate) = fixture();
        let mut denied = policy.clone();
        denied.node_deny.insert(candidate.name.clone());
        assert!(
            resolve_plugin_projection(
                &denied,
                std::slice::from_ref(&candidate),
                Path::new("/bin/plugins")
            )
            .unwrap()
            .mounts
            .is_empty()
        );
        let mut p = policy.clone();
        p.environment_allow.clear();
        assert!(
            resolve_plugin_projection(
                &p,
                std::slice::from_ref(&candidate),
                Path::new("/bin/plugins")
            )
            .unwrap()
            .mounts
            .is_empty()
        );
        let mut p = policy.clone();
        p.node_allow.clear();
        assert!(
            resolve_plugin_projection(
                &p,
                std::slice::from_ref(&candidate),
                Path::new("/bin/plugins")
            )
            .unwrap()
            .mounts
            .is_empty()
        );
        let mut high = candidate.clone();
        high.tier = 2;
        assert!(
            resolve_plugin_projection(&policy, &[high], Path::new("/bin/plugins"))
                .unwrap()
                .mounts
                .is_empty()
        );
    }

    #[test]
    fn plugin_projection_rejects_invalid_names_paths_and_files() {
        use std::os::unix::fs::symlink;
        let (temp, policy, candidate) = fixture();
        for name in ["bad", "noko-", "noko-bad/name"] {
            let mut bad = candidate.clone();
            bad.name = name.to_owned();
            assert!(resolve_plugin_projection(&policy, &[bad], Path::new("/plugins")).is_err());
        }
        assert!(
            resolve_plugin_projection(
                &policy,
                &[candidate.clone(), candidate.clone()],
                Path::new("/plugins")
            )
            .is_err()
        );
        for guest in ["relative", "/plugins/../bad"] {
            assert!(
                resolve_plugin_projection(
                    &policy,
                    std::slice::from_ref(&candidate),
                    Path::new(guest)
                )
                .is_err()
            );
        }
        let link = temp.path().join("link");
        symlink(&candidate.path, &link).unwrap();
        let mut linked = candidate.clone();
        linked.path = link;
        assert!(resolve_plugin_projection(&policy, &[linked], Path::new("/plugins")).is_err());
        for mode in [0o644, 0o4755, 0o2755, 0o775, 0o757] {
            std::fs::set_permissions(&candidate.path, std::fs::Permissions::from_mode(mode))
                .unwrap();
            assert!(
                resolve_plugin_projection(
                    &policy,
                    std::slice::from_ref(&candidate),
                    Path::new("/plugins")
                )
                .is_err()
            );
        }
    }

    #[test]
    fn plugin_projection_custody_and_inode_drift() {
        let (temp, policy, candidate) = fixture();
        let projection = resolve_plugin_projection(
            &policy,
            std::slice::from_ref(&candidate),
            Path::new("/plugins"),
        )
        .unwrap();
        let custody = projection.stage_into(&temp.path().join("custody")).unwrap();
        assert_ne!(custody.mounts[0].source, candidate.path);
        assert_eq!(
            std::fs::metadata(temp.path().join("custody"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o700
        );
        custody.revalidate().unwrap();
        let replacement = temp.path().join("replacement");
        std::fs::write(&replacement, b"binary").unwrap();
        std::fs::set_permissions(&replacement, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::rename(replacement, &candidate.path).unwrap();
        assert!(custody.revalidate().is_err());
    }

    #[test]
    fn plugin_projection_rejects_permissions_drift() {
        let (_temp, policy, candidate) = fixture();
        let projection = resolve_plugin_projection(
            &policy,
            std::slice::from_ref(&candidate),
            Path::new("/plugins"),
        )
        .unwrap();
        std::fs::set_permissions(&candidate.path, std::fs::Permissions::from_mode(0o777)).unwrap();
        assert!(projection.revalidate().is_err());
    }
}
