use std::path::{Path, PathBuf};

use noko_fsafe::{
    Container, FsafeError, OwnerCheck, Root, check_owner_policy, current_euid, valid_rel,
};

use super::{WorkerCredential, WorkerError};
use crate::{EnvMap, policy::runtime_directory};

const DIRECTORY: OwnerCheck = OwnerCheck {
    want_dir: true,
    require_single_link: false,
    allowed_perm: Some(0o700),
};
const FILE: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};
const MAX_CREDENTIALS: usize = 1024;
const MAX_CREDENTIAL_BYTES: usize = 1_000_000;

/// Private HOME pinned to the exact path the confinement launcher supplied.
/// The caller obtains the expected path from launcher authority, never stdin.
pub struct WorkerGuestHome {
    path: PathBuf,
    root: Root,
    parent: Root,
}

impl WorkerGuestHome {
    pub fn verify(expected_home: &Path, env: &EnvMap) -> Result<Self, WorkerError> {
        let injected = env.get("HOME").ok_or(WorkerError::GuestRefused)?;
        if expected_home.to_str() != Some(injected.as_str())
            || expected_home.file_name().is_none_or(|name| name != "home")
        {
            return Err(WorkerError::GuestRefused);
        }
        let (path, identity) =
            runtime_directory(expected_home, false).map_err(|_| WorkerError::GuestRefused)?;
        if path.as_os_str() != expected_home.as_os_str() {
            return Err(WorkerError::GuestRefused);
        }
        let parent_path = path.parent().ok_or(WorkerError::GuestRefused)?;
        if parent_path == Path::new("/") {
            return Err(WorkerError::GuestRefused);
        }
        let parent = Root::open(parent_path, true, None).map_err(|_| WorkerError::GuestRefused)?;
        let root = parent
            .open_dir("home")
            .map_err(|_| WorkerError::GuestRefused)?;
        if Some(root.identity()) != identity {
            return Err(WorkerError::GuestRefused);
        }
        let home = Self { path, root, parent };
        home.require_current()?;
        Ok(home)
    }

    pub(super) fn require_current(&self) -> Result<(), WorkerError> {
        let current = Root::open(&self.path, true, None).map_err(|_| WorkerError::GuestRefused)?;
        if current.identity() != self.root.identity()
            || self
                .parent
                .stat_at("home")
                .map_err(|_| WorkerError::GuestRefused)?
                .info
                .identity
                != current.identity()
            || self.parent.stable_path().ok().as_deref() != self.path.parent()
        {
            return Err(WorkerError::GuestRefused);
        }
        private_directory(&self.parent)?;
        private_directory(&self.root)
    }

    pub(super) fn install_credentials(
        &self,
        credentials: &[WorkerCredential],
    ) -> Result<(), WorkerError> {
        if credentials.is_empty() {
            return Ok(());
        }
        let mut targets: Vec<&Path> = Vec::with_capacity(credentials.len().min(MAX_CREDENTIALS));
        if credentials.len() > MAX_CREDENTIALS {
            return Err(WorkerError::GuestRefused);
        }
        for credential in credentials {
            let text = &credential.home_path;
            let path = Path::new(text);
            if !valid_rel(text)
                || text.len() > 4095
                || text.bytes().any(|b| b.is_ascii_control())
                || credential.value.is_empty()
                || credential.value.len() > MAX_CREDENTIAL_BYTES
                || targets
                    .iter()
                    .any(|other| path.starts_with(other) || other.starts_with(path))
            {
                return Err(WorkerError::GuestRefused);
            }
            targets.push(path);
        }
        self.require_current()?;
        if !self
            .root
            .names_at("")
            .map_err(|_| WorkerError::GuestRefused)?
            .is_empty()
        {
            return Err(WorkerError::GuestRefused);
        }
        if credentials
            .iter()
            .try_for_each(|credential| self.write_credential(credential))
            .and_then(|()| self.require_current())
            .is_err()
        {
            let _ = self.root.remove_tree_contents();
            return Err(WorkerError::GuestRefused);
        }
        Ok(())
    }

    fn write_credential(&self, credential: &WorkerCredential) -> Result<(), WorkerError> {
        let (parent, leaf) =
            noko_fsafe::split_leaf(&credential.home_path).map_err(|_| WorkerError::GuestRefused)?;
        let mut root = self
            .root
            .open_dir("")
            .map_err(|_| WorkerError::GuestRefused)?;
        for component in parent.split('/').filter(|part| !part.is_empty()) {
            match root.mkdir_at(component, 0o700) {
                Ok(()) | Err(FsafeError::AlreadyExists) => {}
                Err(_) => return Err(WorkerError::GuestRefused),
            }
            root = root
                .open_dir(component)
                .map_err(|_| WorkerError::GuestRefused)?;
            private_directory(&root)?;
        }
        if !matches!(root.stat_at(&leaf), Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound)
        {
            return Err(WorkerError::GuestRefused);
        }
        let staging = Container::create(&self.path, "noko-worker-credential-")
            .map_err(|_| WorkerError::GuestRefused)?;
        let name = staging
            .path()
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or(WorkerError::GuestRefused)?;
        let stage = self
            .root
            .open_dir(name)
            .map_err(|_| WorkerError::GuestRefused)?;
        if stage.identity() != staging.root().identity() {
            return Err(WorkerError::GuestRefused);
        }
        private_directory(&stage)?;
        stage
            .write_atomic_without_acl("value", credential.value.as_bytes(), 0o600)
            .map_err(|_| WorkerError::GuestRefused)?;
        let source = stage
            .stat_regular_without_acl("value")
            .map_err(|_| WorkerError::GuestRefused)?;
        self.root
            .rename_exclusive(&format!("{name}/value"), &credential.home_path)
            .map_err(|_| WorkerError::GuestRefused)?;
        let info = root
            .stat_regular_without_acl(&leaf)
            .map_err(|_| WorkerError::GuestRefused)?;
        if info.identity != source.identity {
            return Err(WorkerError::GuestRefused);
        }
        check_owner_policy(&info, &FILE, current_euid()).map_err(|_| WorkerError::GuestRefused)?;
        staging.destroy().map_err(|_| WorkerError::GuestRefused)
    }
}

fn private_directory(root: &Root) -> Result<(), WorkerError> {
    let info = root
        .stat_at("")
        .map_err(|_| WorkerError::GuestRefused)?
        .info;
    check_owner_policy(&info, &DIRECTORY, current_euid()).map_err(|_| WorkerError::GuestRefused)?;
    if root.has_extended_acl().unwrap_or(true) {
        return Err(WorkerError::GuestRefused);
    }
    Ok(())
}
