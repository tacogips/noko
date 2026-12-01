//! Owner-provisioned local Apple runtime artifacts. No reference resolution occurs here.
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::{self, Write},
    os::unix::fs::{FileExt, MetadataExt},
    path::PathBuf,
    sync::Arc,
};

const MAX_ARTIFACT_BYTES: u64 = 64 * 1024 * 1024 * 1024;

/// Owner-supplied relative path and SHA-256 commitment beneath a pinned root.
pub struct AppleArtifact<'a> {
    pub root: &'a noko_fsafe::Root,
    pub relative_path: &'a str,
    pub sha256: &'a str,
}

struct VerifiedArtifact {
    file: File,
    identity: noko_fsafe::Identity,
    size: u64,
    digest: String,
    executable: bool,
    ext4: bool,
}

/// Exact, descriptor-backed artifacts provisioned by the host owner.
///
/// Descriptors pin file identity, not immutability. The native lifecycle must
/// establish protected immutable execution copies before using these bytes.
pub struct AppleArtifactSet {
    workload: VerifiedArtifact,
    init: VerifiedArtifact,
    kernel: VerifiedArtifact,
    helper: VerifiedArtifact,
}

impl std::fmt::Debug for AppleArtifactSet {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AppleArtifactSet").finish_non_exhaustive()
    }
}

fn denied() -> io::Error {
    io::Error::new(io::ErrorKind::PermissionDenied, "invalid Apple artifact")
}

impl VerifiedArtifact {
    fn open(spec: AppleArtifact<'_>, executable: bool, ext4: bool) -> io::Result<Self> {
        if spec.sha256.len() != 64
            || !spec
                .sha256
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(denied());
        }
        let info = spec
            .root
            .stat_at(spec.relative_path)
            .map_err(|_| denied())?
            .info;
        let fd = spec
            .root
            .open_readonly_descriptor_at_identity(
                spec.relative_path,
                MAX_ARTIFACT_BYTES,
                info.identity,
            )
            .map_err(|_| denied())?;
        let artifact = Self {
            file: fd.into(),
            identity: info.identity,
            size: info.size,
            digest: spec.sha256.to_owned(),
            executable,
            ext4,
        };
        artifact.verify()?;
        Ok(artifact)
    }

    fn copy_to(&self, root: &noko_fsafe::Root, name: &str, writable: bool) -> io::Result<Self> {
        self.copy_to_with_clone(root, name, writable, true)
    }

    fn copy_to_with_clone(
        &self,
        root: &noko_fsafe::Root,
        name: &str,
        writable: bool,
        try_clone: bool,
    ) -> io::Result<Self> {
        #[cfg(target_os = "macos")]
        let cloned = if try_clone {
            match rustix::fs::fclonefileat(
                &self.file,
                root,
                name,
                rustix::fs::CloneFlags::NOOWNERCOPY,
            ) {
                Ok(()) => true,
                Err(rustix::io::Errno::XDEV | rustix::io::Errno::NOTSUP) => false,
                Err(error) => return Err(io::Error::from_raw_os_error(error.raw_os_error())),
            }
        } else {
            false
        };
        #[cfg(not(target_os = "macos"))]
        let cloned = {
            let _ = try_clone;
            false
        };
        use rustix::fs::{Mode, OFlags};
        let flags = OFlags::CLOEXEC
            | OFlags::NOFOLLOW
            | OFlags::NONBLOCK
            | if cloned {
                OFlags::RDONLY
            } else {
                OFlags::RDWR | OFlags::CREATE | OFlags::EXCL
            };
        let mut output = File::from(rustix::fs::openat(
            root,
            name,
            flags,
            Mode::from_raw_mode(0o600),
        )?);
        let mut offset = 0u64;
        let mut buffer = [0u8; 65536];
        while !cloned && offset < self.size {
            let limit = usize::try_from((self.size - offset).min(buffer.len() as u64))
                .map_err(|_| denied())?;
            let count = self.file.read_at(&mut buffer[..limit], offset)?;
            if count == 0 {
                return Err(denied());
            }
            output.write_all(&buffer[..count])?;
            offset += count as u64;
        }
        rustix::fs::fchmod(
            &output,
            Mode::from_raw_mode(if self.executable {
                0o500
            } else if writable {
                0o600
            } else {
                0o400
            }),
        )?;
        let info = output.metadata()?;
        // Only the runtime needs a writable workload path. The verifier never
        // writes through its descriptor, including for a writable disk copy.
        let file = if !cloned {
            let reopened = File::from(rustix::fs::openat(
                root,
                name,
                OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK,
                Mode::empty(),
            )?);
            let reopened_info = reopened.metadata()?;
            if reopened_info.dev() != info.dev() || reopened_info.ino() != info.ino() {
                return Err(denied());
            }
            reopened
        } else {
            output
        };
        if info.dev() == self.identity.dev && info.ino() == self.identity.ino {
            return Err(denied());
        }
        let copy = Self {
            file,
            identity: noko_fsafe::Identity {
                dev: info.dev(),
                ino: info.ino(),
            },
            size: self.size,
            digest: self.digest.clone(),
            executable: self.executable,
            ext4: self.ext4,
        };
        copy.verify()?;
        Ok(copy)
    }

    fn verify(&self) -> io::Result<()> {
        let before = self.file.metadata()?;
        if before.dev() != self.identity.dev
            || before.ino() != self.identity.ino
            || before.len() != self.size
            || before.len() == 0
            || before.len() > MAX_ARTIFACT_BYTES
            || before.nlink() != 1
            || before.uid() != noko_fsafe::current_euid()
            || before.mode() & 0o022 != 0
            || (self.executable && before.mode() & 0o111 == 0)
        {
            return Err(denied());
        }
        if self.ext4 {
            let mut magic = [0; 2];
            if self.file.read_at(&mut magic, 1080)? != 2 || magic != [0x53, 0xef] {
                return Err(denied());
            }
        }
        let mut hash = Sha256::new();
        let mut offset = 0u64;
        let mut buffer = [0u8; 65536];
        while offset < self.size {
            let limit = usize::try_from((self.size - offset).min(buffer.len() as u64))
                .map_err(|_| denied())?;
            let count = self.file.read_at(&mut buffer[..limit], offset)?;
            if count == 0 {
                return Err(denied());
            }
            hash.update(&buffer[..count]);
            offset += count as u64;
        }
        let after = self.file.metadata()?;
        if before.len() != after.len()
            || before.mtime() != after.mtime()
            || before.mtime_nsec() != after.mtime_nsec()
            || before.ctime() != after.ctime()
            || before.ctime_nsec() != after.ctime_nsec()
            || hash
                .finalize()
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect::<String>()
                != self.digest
        {
            return Err(denied());
        }
        Ok(())
    }
}

/// Private execution copies retained for one native lifecycle. The host owner and
/// staging parent must remain trusted throughout the attempt. Dropping this owner
/// deliberately leaves its directory in place; retire it only after shutdown is confirmed.
pub struct AppleArtifactCopies {
    container: Option<noko_fsafe::Container>,
    workload: VerifiedArtifact,
    init: VerifiedArtifact,
    kernel: VerifiedArtifact,
    helper: VerifiedArtifact,
}

impl AppleArtifactCopies {
    /// Revalidate the private directory and all copied bytes before handing paths to a native helper.
    pub fn verify(&self) -> io::Result<()> {
        let directory = self.container.as_ref().ok_or_else(denied)?;
        directory.require_identity().map_err(|_| denied())?;
        if directory.root().stable_path().map_err(|_| denied())? != directory.path()
            || !directory
                .root()
                .staging_parent_acl_safe()
                .map_err(|_| denied())?
        {
            return Err(denied());
        }
        for (name, artifact) in [
            ("workload", &self.workload),
            ("init", &self.init),
            ("kernel", &self.kernel),
            ("helper", &self.helper),
        ] {
            let entry = directory.root().stat_at(name).map_err(|_| denied())?;
            if entry.info.identity != artifact.identity {
                return Err(denied());
            }
            artifact.verify()?;
        }
        Ok(())
    }

    /// Return paths only after validating the retained copies and directory.
    pub fn paths(&self) -> io::Result<[PathBuf; 4]> {
        self.verify()?;
        let path = self.container.as_ref().ok_or_else(denied)?.path();
        Ok([
            path.join("workload"),
            path.join("init"),
            path.join("kernel"),
            path.join("helper"),
        ])
    }

    /// Remove the private directory once native shutdown has been confirmed.
    pub fn retire(mut self) -> io::Result<()> {
        self.container
            .take()
            .ok_or_else(denied)?
            .destroy()
            .map_err(|_| denied())
    }
}

impl AppleArtifactSet {
    /// Create independent verified copies beneath a trusted, ACL-safe staging parent.
    /// The returned owner must be retained until the helper has completely shut down.
    pub fn copy_for_attempt(&self, parent: noko_fsafe::Root) -> io::Result<AppleArtifactCopies> {
        if !parent.staging_parent_acl_safe().map_err(|_| denied())? {
            return Err(denied());
        }
        let container = noko_fsafe::Container::create_at(parent, "noko-apple-artifacts-")
            .map_err(|_| denied())?;
        let result = (|| {
            container.require_identity().map_err(|_| denied())?;
            if container.root().stable_path().map_err(|_| denied())? != container.path()
                || !container
                    .root()
                    .staging_parent_acl_safe()
                    .map_err(|_| denied())?
            {
                return Err(denied());
            }
            let workload = self.workload.copy_to(container.root(), "workload", true)?;
            let init = self.init.copy_to(container.root(), "init", false)?;
            let kernel = self.kernel.copy_to(container.root(), "kernel", false)?;
            let helper = self.helper.copy_to(container.root(), "helper", false)?;
            Ok((workload, init, kernel, helper))
        })();
        match result {
            Ok((workload, init, kernel, helper)) => {
                let copies = AppleArtifactCopies {
                    container: Some(container),
                    workload,
                    init,
                    kernel,
                    helper,
                };
                Ok(copies)
            }
            Err(error) => {
                let _ = container.destroy();
                Err(error)
            }
        }
    }
    /// Provision four fixed artifacts; callers must obtain commitments from trusted owner configuration.
    pub fn provision(
        workload: AppleArtifact<'_>,
        init: AppleArtifact<'_>,
        kernel: AppleArtifact<'_>,
        helper: AppleArtifact<'_>,
    ) -> io::Result<Arc<Self>> {
        Ok(Arc::new(Self {
            workload: VerifiedArtifact::open(workload, false, true)?,
            init: VerifiedArtifact::open(init, false, true)?,
            kernel: VerifiedArtifact::open(kernel, false, false)?,
            helper: VerifiedArtifact::open(helper, true, false)?,
        }))
    }
    pub(crate) fn verify(&self) -> io::Result<()> {
        self.workload.verify()?;
        self.init.verify()?;
        self.kernel.verify()?;
        self.helper.verify()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ContainerInventory, ContainerRuntime};
    use std::{os::unix::fs::PermissionsExt, path::Path};

    fn digest(bytes: &[u8]) -> String {
        Sha256::digest(bytes)
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect()
    }

    #[test]
    fn byte_copy_uses_pinned_directory_and_rejects_existing_link() {
        let temp = tempfile::tempdir().unwrap();
        std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let source = temp.path().join("source");
        std::fs::write(&source, b"synthetic helper").unwrap();
        std::fs::set_permissions(&source, std::fs::Permissions::from_mode(0o500)).unwrap();
        let source_root =
            noko_fsafe::Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap();
        let hash = digest(b"synthetic helper");
        let artifact = VerifiedArtifact::open(
            AppleArtifact {
                root: &source_root,
                relative_path: "source",
                sha256: &hash,
            },
            true,
            false,
        )
        .unwrap();
        let staging = temp.path().join("staging");
        std::fs::create_dir(&staging).unwrap();
        std::fs::set_permissions(&staging, std::fs::Permissions::from_mode(0o700)).unwrap();
        let root = noko_fsafe::Root::open(&staging.canonicalize().unwrap(), true, None).unwrap();
        let moved = temp.path().join("moved");
        std::fs::rename(&staging, &moved).unwrap();
        std::fs::create_dir(&staging).unwrap();
        std::fs::set_permissions(&staging, std::fs::Permissions::from_mode(0o700)).unwrap();
        let copy = artifact
            .copy_to_with_clone(&root, "helper", false, false)
            .unwrap();
        assert_eq!(
            std::fs::read(moved.join("helper")).unwrap(),
            b"synthetic helper"
        );
        assert_eq!(
            std::fs::metadata(moved.join("helper")).unwrap().mode() & 0o777,
            0o500
        );
        assert!(!staging.join("helper").exists());
        copy.verify().unwrap();
        assert!(copy.file.write_at(b"changed", 0).is_err());
        assert_eq!(
            std::fs::read(moved.join("helper")).unwrap(),
            b"synthetic helper"
        );
        std::os::unix::fs::symlink(&source, moved.join("link")).unwrap();
        assert!(
            artifact
                .copy_to_with_clone(&root, "link", false, false)
                .is_err()
        );
        assert_eq!(std::fs::read(source).unwrap(), b"synthetic helper");

        let disk_artifact = VerifiedArtifact::open(
            AppleArtifact {
                root: &source_root,
                relative_path: "source",
                sha256: &hash,
            },
            false,
            false,
        )
        .unwrap();
        let writable_copy = disk_artifact
            .copy_to_with_clone(&root, "writable", true, false)
            .unwrap();
        assert_eq!(
            std::fs::metadata(moved.join("writable")).unwrap().mode() & 0o777,
            0o600
        );
        assert!(writable_copy.file.write_at(b"changed", 0).is_err());
    }

    #[test]
    fn inventory_binds_only_provisioned_identity_and_detects_changed_bytes() {
        let temp = tempfile::tempdir().unwrap();
        std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut disk = vec![0; 2048];
        disk[1080..1082].copy_from_slice(&[0x53, 0xef]);
        for name in ["workload", "init"] {
            std::fs::write(temp.path().join(name), &disk).unwrap();
            std::fs::set_permissions(
                temp.path().join(name),
                std::fs::Permissions::from_mode(0o600),
            )
            .unwrap();
        }
        std::fs::write(temp.path().join("kernel"), b"kernel").unwrap();
        std::fs::set_permissions(
            temp.path().join("kernel"),
            std::fs::Permissions::from_mode(0o600),
        )
        .unwrap();
        std::fs::write(temp.path().join("helper"), b"helper").unwrap();
        std::fs::set_permissions(
            temp.path().join("helper"),
            std::fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        let root =
            noko_fsafe::Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap();
        let disk_hash = digest(&disk);
        let kernel_hash = digest(b"kernel");
        let helper_hash = digest(b"helper");
        let spec = |relative_path, sha256| AppleArtifact {
            root: &root,
            relative_path,
            sha256,
        };
        assert!(
            AppleArtifactSet::provision(
                spec("workload", &kernel_hash),
                spec("init", &disk_hash),
                spec("kernel", &kernel_hash),
                spec("helper", &helper_hash)
            )
            .is_err()
        );
        let artifacts = AppleArtifactSet::provision(
            spec("workload", &disk_hash),
            spec("init", &disk_hash),
            spec("kernel", &kernel_hash),
            spec("helper", &helper_hash),
        )
        .unwrap();
        let image = format!("sha256:{}", "a".repeat(64));
        let other = format!("sha256:{}", "b".repeat(64));
        let runner = Path::new("/approved/runner");
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::AppleContainer,
                runner.into(),
                [image.clone(), other.clone()],
            )
            .unwrap();
        assert!(
            inventory
                .bind_apple_artifacts(runner, "mutable:tag", artifacts.clone())
                .is_err()
        );
        let parent =
            noko_fsafe::Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap();
        let retained = artifacts.copy_for_attempt(parent).unwrap();
        let retained_path = retained.paths().unwrap()[0].parent().unwrap().to_path_buf();
        drop(retained);
        assert!(retained_path.exists());
        noko_fsafe::Container::open(&retained_path, "noko-apple-artifacts-")
            .unwrap()
            .destroy()
            .unwrap();
        let parent =
            noko_fsafe::Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap();
        let copies = artifacts.copy_for_attempt(parent).unwrap();
        let paths = copies.paths().unwrap();
        assert_eq!(std::fs::metadata(&paths[0]).unwrap().mode() & 0o777, 0o600);
        assert_eq!(std::fs::metadata(&paths[1]).unwrap().mode() & 0o777, 0o400);
        assert_eq!(std::fs::metadata(&paths[2]).unwrap().mode() & 0o777, 0o400);
        assert_eq!(std::fs::metadata(&paths[3]).unwrap().mode() & 0o777, 0o500);
        assert_ne!(
            std::fs::metadata(&paths[0]).unwrap().ino(),
            std::fs::metadata(temp.path().join("workload"))
                .unwrap()
                .ino()
        );
        assert_eq!(std::fs::read(&paths[0]).unwrap(), disk);
        disk[0] = 1;
        std::fs::write(temp.path().join("workload"), &disk).unwrap();
        assert!(copies.verify().is_ok());
        std::fs::set_permissions(&paths[0], std::fs::Permissions::from_mode(0o600)).unwrap();
        std::fs::write(&paths[0], &disk).unwrap();
        assert!(copies.verify().is_err());
        copies.retire().unwrap();
        assert!(!paths[0].exists());
        disk[0] = 0;
        std::fs::write(temp.path().join("workload"), &disk).unwrap();
        inventory
            .bind_apple_artifacts(runner, &image, artifacts)
            .unwrap();
        let target = inventory
            .resolve(ContainerRuntime::AppleContainer, Some(&image), Some(runner))
            .unwrap();
        assert!(target.apple_artifacts().is_ok());
        assert!(
            inventory
                .resolve(ContainerRuntime::AppleContainer, Some(&other), Some(runner))
                .unwrap()
                .apple_artifacts()
                .is_err()
        );
        disk[0] = 1;
        std::fs::write(temp.path().join("workload"), &disk).unwrap();
        assert!(target.apple_artifacts().is_err());
    }
}
