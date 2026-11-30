//! Private, bounded snapshots of explicitly admitted workflow credentials.

use std::path::{Path, PathBuf};

use noko_fsafe::{
    Container, Identity, OwnerCheck, Root, check_owner_policy, current_euid, valid_rel,
};
use noko_workflow::instance::sandbox::Credential;
use zeroize::Zeroizing;

use crate::{SandboxError, ValidatedPolicy, policy::runtime_directory};

const PREFIX: &str = "noko-credentials-";
const MAX_FILES: usize = 1024;
const MAX_BYTES: u64 = 64 * 1024 * 1024;
const FILE: &str = "value";
const PRIVATE_DIRECTORY: OwnerCheck = OwnerCheck {
    want_dir: true,
    require_single_link: false,
    allowed_perm: Some(0o700),
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CredentialFileMode {
    OwnerReadOnly,
    OwnerReadWrite,
}

impl CredentialFileMode {
    const fn permissions(self) -> u32 {
        match self {
            Self::OwnerReadOnly => 0o400,
            Self::OwnerReadWrite => 0o600,
        }
    }
}

/// One private staged file and its guest-home-relative target.
pub struct ProjectedCredential {
    path: PathBuf,
    home_path: String,
    directory: String,
    identity: Identity,
}

impl ProjectedCredential {
    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }

    #[must_use]
    pub fn home_path(&self) -> &str {
        &self.home_path
    }
}

/// Owns the private snapshot until the sandbox has terminated. Explicit close
/// reports cleanup trouble and drop handles early return and cancellation.
#[must_use]
pub struct CredentialProjection {
    container: Option<Container>,
    entries: Vec<ProjectedCredential>,
    check: OwnerCheck,
}

impl CredentialProjection {
    /// Snapshot admitted regular files in a host scratch directory outside
    /// guest-writable roots, preserving the requested guest-home targets.
    pub fn stage(
        parent: &Path,
        policy: &ValidatedPolicy,
        requests: &[Credential],
        mode: CredentialFileMode,
    ) -> Result<Self, SandboxError> {
        let sources = validate_requests(policy, requests)?;
        let (parent, parent_id) = runtime_directory(parent, false)?;
        if policy
            .write_paths()
            .iter()
            .chain(policy.reserved_owner_paths())
            .any(|path| parent.starts_with(path))
        {
            return Err(blocked(
                "credential projection parent is inside a protected path",
            ));
        }
        let pinned_parent = Root::open(&parent, true, None)
            .map_err(|_| blocked("cannot pin credential staging parent"))?;
        if Some(pinned_parent.identity()) != parent_id
            || !pinned_parent.staging_parent_acl_safe().unwrap_or(false)
        {
            return Err(blocked(
                "credential staging parent has an unsafe ACL or changed",
            ));
        }
        let container = Container::create(&parent, PREFIX)
            .map_err(|_| blocked("cannot create private credential projection"))?;
        let mut projection = Self {
            container: Some(container),
            entries: Vec::with_capacity(sources.len()),
            check: OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(mode.permissions()),
            },
        };
        let root = projection.container()?;
        let (current_parent, current_id) = runtime_directory(&parent, false)?;
        if parent_id != current_id
            || parent != current_parent
            || root.root().stable_path().ok().as_deref() != Some(root.path())
            || policy
                .write_paths()
                .iter()
                .chain(policy.reserved_owner_paths())
                .any(|path| overlaps(root.path(), path))
        {
            return Err(blocked("private credential projection overlaps or changed"));
        }
        root.require_identity()
            .map_err(|_| blocked("private credential projection changed"))?;
        require_private(root.root())?;
        let mut budget = MAX_BYTES;
        for (index, (request, (source, expected))) in requests.iter().zip(sources).enumerate() {
            let root = projection.container()?;
            let directory = index.to_string();
            root.root()
                .mkdir_at(&directory, 0o700)
                .map_err(|_| blocked("cannot create private credential entry"))?;
            let isolated = root
                .root()
                .open_dir(&directory)
                .map_err(|_| blocked("cannot pin private credential entry"))?;
            require_private(&isolated)?;
            let bytes = Zeroizing::new(read_source(&source, expected, budget)?);
            budget -= bytes.len() as u64;
            isolated
                .write_atomic_without_acl(FILE, &bytes, mode.permissions())
                .map_err(|_| blocked("cannot write private credential entry"))?;
            let info = isolated
                .stat_regular_without_acl(FILE)
                .map_err(|_| blocked("cannot inspect ACL-free private credential file"))?;
            check_owner_policy(&info, &projection.check, current_euid())
                .map_err(|_| blocked("private credential file has invalid permissions"))?;
            let path = root.path().join(&directory).join(FILE);
            projection.entries.push(ProjectedCredential {
                path,
                directory,
                home_path: request.home_path.clone(),
                identity: info.identity,
            });
        }
        projection.entries()?;
        Ok(projection)
    }

    /// Verify the snapshot remains bound before supplying its paths as
    /// read-only sandbox mounts.
    pub fn entries(&self) -> Result<&[ProjectedCredential], SandboxError> {
        let root = self.container()?;
        root.require_identity()
            .map_err(|_| blocked("private credential projection changed"))?;
        if root.root().stable_path().ok().as_deref() != Some(root.path()) {
            return Err(blocked("private credential projection path changed"));
        }
        require_private(root.root())?;
        let uid = current_euid();
        for entry in &self.entries {
            let directory = root
                .root()
                .open_dir(&entry.directory)
                .map_err(|_| blocked("private credential directory changed"))?;
            require_private(&directory)?;
            let current = directory
                .stat_regular_without_acl(FILE)
                .map_err(|_| blocked("private credential file or ACL changed"))?;
            check_owner_policy(&current, &self.check, uid)
                .map_err(|_| blocked("private credential file changed"))?;
            if current.identity != entry.identity {
                return Err(blocked("private credential file changed"));
            }
        }
        Ok(&self.entries)
    }

    /// Remove the pinned credential tree and report a cleanup failure.
    pub fn close(mut self) -> Result<(), SandboxError> {
        if let Some(root) = self.container.take() {
            root.destroy()
                .map_err(|_| blocked("cannot remove private credential projection"))?;
        }
        Ok(())
    }

    fn container(&self) -> Result<&Container, SandboxError> {
        self.container
            .as_ref()
            .ok_or_else(|| blocked("private credential projection is closed"))
    }
}

impl Drop for CredentialProjection {
    fn drop(&mut self) {
        if let Some(root) = self.container.take() {
            let _ = root.destroy();
        }
    }
}

fn validate_requests(
    policy: &ValidatedPolicy,
    requests: &[Credential],
) -> Result<Vec<(PathBuf, Identity)>, SandboxError> {
    if requests.len() > MAX_FILES {
        return Err(blocked("too many credential projection files"));
    }
    let mut targets: Vec<&Path> = Vec::with_capacity(requests.len());
    let mut sources = Vec::with_capacity(requests.len());
    for request in requests {
        let text = &request.home_path;
        let target = Path::new(text);
        if text.len() > 4095
            || !valid_rel(text)
            || text.bytes().any(|byte| byte.is_ascii_control())
            || targets.iter().any(|other| overlaps(target, other))
        {
            return Err(blocked("invalid or overlapping credential home target"));
        }
        targets.push(target);
        sources.push(policy.credential_source(Path::new(&request.source))?);
    }
    Ok(sources)
}

fn read_source(path: &Path, expected: Identity, budget: u64) -> Result<Vec<u8>, SandboxError> {
    let failed = || blocked("cannot read the admitted regular credential file within its limit");
    let parent = path.parent().ok_or_else(failed)?;
    let leaf = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or_else(failed)?;
    let root = Root::open(parent, true, None).map_err(|_| failed())?;
    root.read_file_at_identity(leaf, budget, expected)
        .map_err(|_| failed())
}

fn require_private(directory: &Root) -> Result<(), SandboxError> {
    let info = directory
        .stat_at("")
        .map_err(|_| blocked("cannot verify private credential directory"))?
        .info;
    check_owner_policy(&info, &PRIVATE_DIRECTORY, current_euid())
        .map_err(|_| blocked("private credential directory has invalid permissions"))?;
    if directory.has_extended_acl().unwrap_or(true) {
        return Err(blocked(
            "private credential directory has an extended or unverifiable ACL",
        ));
    }
    Ok(())
}

fn overlaps(left: &Path, right: &Path) -> bool {
    left.starts_with(right) || right.starts_with(left)
}

fn blocked(reason: &'static str) -> SandboxError {
    SandboxError::PolicyBlocked(reason)
}
