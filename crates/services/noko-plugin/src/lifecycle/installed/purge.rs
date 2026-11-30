use noko_fsafe::{Root, SyncMode};
use serde::{Deserialize, Serialize};

use crate::manifest::PluginId;

use super::{
    LifecycleError,
    journal::{Inode, identity_at, require_private, scrub_unpublished_special_entries},
};

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Purge {
    config: Target,
    state: Target,
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Target {
    parent: Inode,
    directory: Option<Inode>,
}

impl Purge {
    pub(super) fn capture(scope: &Root, id: &PluginId) -> Result<Self, LifecycleError> {
        Ok(Self {
            config: Target::capture(&scope.open_dir("config")?, id)?,
            state: Target::capture(&scope.open_dir("state")?, id)?,
        })
    }

    pub(super) fn apply(&self, scope: &Root, id: &PluginId) -> Result<(), LifecycleError> {
        let config = scope.open_dir("config")?;
        let state = scope.open_dir("state")?;
        self.config.preflight(&config, id)?;
        self.state.preflight(&state, id)?;
        self.config.remove(&config, id)?;
        self.state.remove(&state, id)
    }
}

impl Target {
    fn capture(parent: &Root, id: &PluginId) -> Result<Self, LifecycleError> {
        let target = Self {
            parent: parent.identity().into(),
            directory: identity_at(parent, id.as_str())?,
        };
        target.preflight(parent, id)?;
        Ok(target)
    }

    fn preflight(&self, parent: &Root, id: &PluginId) -> Result<Option<Root>, LifecycleError> {
        require_private(parent)?;
        if Inode::from(parent.identity()) != self.parent {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        let Some(found) = identity_at(parent, id.as_str())? else {
            return Ok(None);
        };
        let directory = parent.open_dir(id.as_str())?;
        if Some(found) != self.directory || Inode::from(directory.identity()) != found {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        require_private(&directory)?;
        Ok(Some(directory))
    }

    fn remove(&self, parent: &Root, id: &PluginId) -> Result<(), LifecycleError> {
        if let Some(directory) = self.preflight(parent, id)? {
            scrub_unpublished_special_entries(&directory)?;
            if identity_at(parent, id.as_str())? != self.directory {
                return Err(LifecycleError::AmbiguousInstalledTransaction);
            }
            parent.remove_sealed_tree(id.as_str())?;
        }
        parent.sync_dir(SyncMode::FullBarrier)?;
        Ok(())
    }
}
