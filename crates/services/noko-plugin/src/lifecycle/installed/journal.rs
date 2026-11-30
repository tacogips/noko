use std::path::Path;

use noko_fsafe::{FileKind, FsafeError, Identity, OwnerCheck, Root, SyncMode, current_euid};
use serde::{Deserialize, Serialize};

use crate::{
    manifest::PluginId,
    registry::{INSTALLED_DIR, INSTALLED_JOURNAL, PluginRecord, PluginSource, RegistrySnapshot},
};

use super::{LifecycleError, purge::Purge};

pub(super) const PREFIX: &str = ".noko-installed-";
pub(super) const STAGE: &str = "stage";
const BACKUP: &str = "previous";
const LIMIT: u64 = 65_536;
const PRIVATE_FILE: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Inode {
    dev: u64,
    ino: u64,
}

impl From<Identity> for Inode {
    fn from(identity: Identity) -> Self {
        Self {
            dev: identity.dev,
            ino: identity.ino,
        }
    }
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "phase", deny_unknown_fields)]
pub(super) enum Change {
    Preparing,
    Ready {
        after: Option<Box<PluginRecord>>,
        stage: Option<Inode>,
    },
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Journal {
    pub(super) id: PluginId,
    pub(super) directory: String,
    pub(super) installed: Inode,
    pub(super) container: Inode,
    pub(super) before: Option<PluginRecord>,
    pub(super) live_before: Option<Inode>,
    pub(super) change: Change,
    pub(super) purge: Option<Purge>,
}

impl Journal {
    pub(super) fn write(&self, root: &Root) -> Result<(), LifecycleError> {
        let bytes =
            serde_json::to_vec(self).map_err(|_| LifecycleError::AmbiguousInstalledTransaction)?;
        if bytes.len() as u64 > LIMIT {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        root.write_atomic(INSTALLED_JOURNAL, &bytes, 0o600)?;
        Ok(())
    }

    pub(super) fn publish(&self, scope: &Root, installed: &Root) -> Result<(), LifecycleError> {
        let Change::Ready { stage, .. } = &self.change else {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        };
        self.verify_root(scope, installed)?;
        let container = self
            .open_container(installed)?
            .ok_or(LifecycleError::AmbiguousInstalledTransaction)?;
        let live = self.id.as_str();
        let backup_path = self.child(BACKUP);
        let stage_path = self.child(STAGE);
        if identity_at(installed, live)? != self.live_before
            || identity_at(&container, BACKUP)?.is_some()
            || identity_at(&container, STAGE)? != *stage
        {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        if let Some(before) = self.live_before {
            self.move_tree(installed, &container, live, &backup_path, before)?;
        }
        if let Some(stage) = stage {
            self.move_tree(installed, &container, &stage_path, live, *stage)?;
        }
        Ok(())
    }

    fn verify_root(&self, scope: &Root, installed: &Root) -> Result<(), LifecycleError> {
        if self.installed != installed.identity().into()
            || self.installed != scope.open_dir(INSTALLED_DIR)?.identity().into()
        {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        Ok(())
    }

    fn open_container(&self, installed: &Root) -> Result<Option<Root>, LifecycleError> {
        if let Some(identity) = identity_at(installed, &self.directory)? {
            if identity != self.container {
                return Err(LifecycleError::AmbiguousInstalledTransaction);
            }
            let container = installed.open_dir(&self.directory)?;
            require_private(&container)?;
            if Inode::from(container.identity()) != identity {
                return Err(LifecycleError::AmbiguousInstalledTransaction);
            }
            for name in container.names_at("")? {
                if name != STAGE && name != BACKUP {
                    return Err(LifecycleError::AmbiguousInstalledTransaction);
                }
            }
            Ok(Some(container))
        } else {
            Ok(None)
        }
    }

    fn child(&self, leaf: &str) -> String {
        format!("{}/{leaf}", self.directory)
    }

    fn move_tree(
        &self,
        installed: &Root,
        container: &Root,
        from: &str,
        to: &str,
        identity: Inode,
    ) -> Result<(), LifecycleError> {
        if installed.open_dir(&self.directory)?.identity() != container.identity()
            || identity_at(installed, from)? != Some(identity)
            || identity_at(installed, to)?.is_some()
        {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        let tree = installed.open_dir(from)?;
        if Inode::from(tree.identity()) != identity {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        // A cross-parent move updates the directory's parent entry. Darwin
        // requires the moved directory to be owner-writable for this syscall.
        set_tree_mode(&tree, 0o700)?;
        installed.rename_exclusive(from, to)?;
        if identity_at(installed, to)? != Some(identity) {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        set_tree_mode(&tree, 0o500)?;
        container.sync_dir(SyncMode::FullBarrier)?;
        installed.sync_dir(SyncMode::FullBarrier)?;
        Ok(())
    }

    fn reconcile(
        &self,
        scope: &Root,
        installed: &Root,
        snapshot: &RegistrySnapshot,
        scope_path: &Path,
    ) -> Result<(), LifecycleError> {
        self.validate(scope_path)?;
        self.verify_root(scope, installed)?;
        let current = snapshot.get(&self.id);
        let container = self.open_container(installed)?;
        let live = identity_at(installed, self.id.as_str())?;
        let backup = container
            .as_ref()
            .map(|root| identity_at(root, BACKUP))
            .transpose()?
            .flatten();
        let staged = container
            .as_ref()
            .map(|root| identity_at(root, STAGE))
            .transpose()?
            .flatten();

        let desired_live = match &self.change {
            Change::Preparing => {
                if current != self.before.as_ref() || live != self.live_before || backup.is_some() {
                    return Err(LifecycleError::AmbiguousInstalledTransaction);
                }
                self.live_before
            }
            Change::Ready { after, stage } => {
                if backup.is_some_and(|old| Some(old) != self.live_before)
                    || staged.is_some_and(|found| Some(found) != *stage)
                {
                    return Err(LifecycleError::AmbiguousInstalledTransaction);
                }
                if current == after.as_deref() {
                    if live != *stage || staged.is_some() {
                        return Err(LifecycleError::AmbiguousInstalledTransaction);
                    }
                    if let Some(purge) = &self.purge {
                        purge.apply(scope, &self.id)?;
                    }
                    *stage
                } else if current == self.before.as_ref() {
                    self.restore(installed, container.as_ref(), live, backup, staged, *stage)?;
                    self.live_before
                } else {
                    return Err(LifecycleError::AmbiguousInstalledTransaction);
                }
            }
        };
        if identity_at(installed, self.id.as_str())? != desired_live {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        if let Some(live) = desired_live {
            let tree = installed.open_dir(self.id.as_str())?;
            if Inode::from(tree.identity()) != live {
                return Err(LifecycleError::AmbiguousInstalledTransaction);
            }
            set_tree_mode(&tree, 0o500)?;
        }
        if let Some(container) = container {
            if matches!(self.change, Change::Preparing) && staged.is_some() {
                let stage = container.open_dir(STAGE)?;
                if Some(Inode::from(stage.identity())) != staged {
                    return Err(LifecycleError::AmbiguousInstalledTransaction);
                }
                scrub_unpublished_special_entries(&stage)?;
            }
            if identity_at(installed, &self.directory)? != Some(self.container) {
                return Err(LifecycleError::AmbiguousInstalledTransaction);
            }
            installed.remove_sealed_tree(&self.directory)?;
        }
        installed.sync_dir(SyncMode::FullBarrier)?;
        scope.remove_file(INSTALLED_JOURNAL)?;
        scope.sync_dir(SyncMode::FullBarrier)?;
        Ok(())
    }

    fn restore(
        &self,
        installed: &Root,
        container: Option<&Root>,
        mut live: Option<Inode>,
        backup: Option<Inode>,
        staged: Option<Inode>,
        next: Option<Inode>,
    ) -> Result<(), LifecycleError> {
        if self.live_before.is_some() {
            match (live == self.live_before, backup == self.live_before) {
                (true, false) | (false, true) => {}
                _ => return Err(LifecycleError::AmbiguousInstalledTransaction),
            }
        }
        if let Some(found) = live.filter(|found| Some(*found) != self.live_before) {
            if Some(found) != next || staged.is_some() {
                return Err(LifecycleError::AmbiguousInstalledTransaction);
            }
            let container = container.ok_or(LifecycleError::AmbiguousInstalledTransaction)?;
            self.move_tree(
                installed,
                container,
                self.id.as_str(),
                &self.child(STAGE),
                found,
            )?;
            live = None;
        }
        if let Some(backup) = backup {
            let container = container.ok_or(LifecycleError::AmbiguousInstalledTransaction)?;
            if live.is_some() {
                return Err(LifecycleError::AmbiguousInstalledTransaction);
            }
            self.move_tree(
                installed,
                container,
                &self.child(BACKUP),
                self.id.as_str(),
                backup,
            )?;
        }
        if identity_at(installed, self.id.as_str())? != self.live_before {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        Ok(())
    }

    fn validate(&self, scope_path: &Path) -> Result<(), LifecycleError> {
        let valid_name = self.directory.strip_prefix(PREFIX).is_some_and(|suffix| {
            suffix.len() == 32
                && suffix
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        });
        let path = scope_path.join(INSTALLED_DIR).join(self.id.as_str());
        let valid_record = |record: &PluginRecord| {
            record.id() == &self.id
                && record.source_kind() == PluginSource::Installed
                && record.root_path() == path
        };
        let valid_change = match &self.change {
            Change::Preparing => self.purge.is_none(),
            Change::Ready { after, stage } => {
                after.is_some() == stage.is_some()
                    && (after.is_none() || self.purge.is_none())
                    && self.before.as_ref() != after.as_deref()
                    && self.live_before != *stage
                    && after.as_deref().is_none_or(valid_record)
            }
        };
        if !valid_name
            || !valid_change
            || self.before.is_some() != self.live_before.is_some()
            || !self.before.as_ref().is_none_or(valid_record)
        {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        Ok(())
    }
}

pub(super) fn recover(
    scope: &Root,
    installed: &Root,
    snapshot: &RegistrySnapshot,
    scope_path: &Path,
) -> Result<(), LifecycleError> {
    let bytes = match scope.read_file_checked(INSTALLED_JOURNAL, LIMIT, &PRIVATE_FILE) {
        Ok(bytes) => bytes,
        Err(error) if not_found(&error) => return Ok(()),
        Err(error) => return Err(error.into()),
    };
    let journal: Journal = serde_json::from_slice(&bytes)
        .map_err(|_| LifecycleError::AmbiguousInstalledTransaction)?;
    journal.reconcile(scope, installed, snapshot, scope_path)
}

pub(super) fn open_installed(scope: &Root) -> Result<Root, LifecycleError> {
    let root = scope.open_dir(INSTALLED_DIR)?;
    require_private(&root)?;
    Ok(root)
}

pub(super) fn identity_at(root: &Root, path: &str) -> Result<Option<Inode>, LifecycleError> {
    match root.stat_at(path) {
        Ok(stat) if stat.info.kind == FileKind::Directory => Ok(Some(stat.info.identity.into())),
        Ok(_) => Err(LifecycleError::AmbiguousInstalledTransaction),
        Err(error) if not_found(&error) => Ok(None),
        Err(error) => Err(error.into()),
    }
}

pub(super) fn require_private(root: &Root) -> Result<(), LifecycleError> {
    let info = root.stat_at("")?.info;
    if info.kind != FileKind::Directory || info.uid != current_euid() || info.mode & 0o7777 != 0o700
    {
        return Err(LifecycleError::AmbiguousInstalledTransaction);
    }
    Ok(())
}

pub(super) fn scrub_unpublished_special_entries(root: &Root) -> Result<(), LifecycleError> {
    for leaf in root.names_at("")? {
        let stat = root.stat_at(&leaf)?;
        match stat.info.kind {
            FileKind::Directory => {
                let child = root.open_dir(&leaf)?;
                if child.identity() != stat.info.identity {
                    return Err(LifecycleError::AmbiguousInstalledTransaction);
                }
                scrub_unpublished_special_entries(&child)?;
            }
            FileKind::Regular => {}
            FileKind::Symlink | FileKind::Special => root.remove_file(&leaf)?,
        }
    }
    Ok(())
}

#[cfg(unix)]
pub(super) fn set_tree_mode(root: &Root, mode: u32) -> Result<(), LifecycleError> {
    use rustix::fs::{self, Mode};

    let current = root.stat_at("")?.info;
    if current.uid != current_euid() || ![0o500, 0o700].contains(&(current.mode & 0o7777)) {
        return Err(LifecycleError::AmbiguousInstalledTransaction);
    }
    if current.mode & 0o7777 != mode {
        let directory = crate::lifecycle::pin::open_directory_fd(root)?;
        fs::fchmod(directory, Mode::from_raw_mode(mode as _)).map_err(|error| FsafeError::Io {
            op: "set installed plugin directory mode",
            path: String::new(),
            source: error.into(),
        })?;
        root.sync_dir(SyncMode::FullBarrier)?;
    }
    Ok(())
}

#[cfg(not(unix))]
pub(super) fn set_tree_mode(_root: &Root, _mode: u32) -> Result<(), LifecycleError> {
    Err(FsafeError::Unsupported.into())
}

fn not_found(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == std::io::ErrorKind::NotFound)
}
