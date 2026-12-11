use std::collections::BTreeSet;

use noko_fsafe::{FsafeError, OwnerCheck, Root};

use super::{MAX_REGISTRY_BYTES, PluginStore, RegistryError};
use crate::manifest::PluginId;

const FILE: &str = "auto-install-suppressed.json";
const POLICY: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};

fn read(root: &Root) -> Result<BTreeSet<PluginId>, RegistryError> {
    let bytes = match root.read_file_checked(FILE, MAX_REGISTRY_BYTES, &POLICY) {
        Ok(bytes) => bytes,
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            return Ok(BTreeSet::new());
        }
        Err(FsafeError::TooLarge) => return Err(RegistryError::Limit),
        Err(error) => return Err(error.into()),
    };
    let ids: Vec<PluginId> =
        serde_json::from_slice(&bytes).map_err(|_| RegistryError::InvalidDocument)?;
    if ids.windows(2).any(|pair| pair[0] >= pair[1]) {
        return Err(RegistryError::InvalidDocument);
    }
    Ok(ids.into_iter().collect())
}

impl PluginStore {
    /// Record an explicit uninstall so the plugin is not automatically reinstalled.
    pub fn suppress_auto_install(&self, id: &PluginId) -> Result<(), RegistryError> {
        self.change_suppression(id, true)
    }

    /// Clear a previous explicit-uninstall suppression.
    pub fn clear_auto_install_suppression(&self, id: &PluginId) -> Result<(), RegistryError> {
        self.change_suppression(id, false)
    }

    /// Check whether automatic installation was suppressed for this plugin.
    pub fn auto_install_suppressed(&self, id: &PluginId) -> Result<bool, RegistryError> {
        self.update_installed(|root, _| Ok(read(root)?.contains(id)))
    }

    fn change_suppression(&self, id: &PluginId, suppressed: bool) -> Result<(), RegistryError> {
        self.update_installed(|root, _| {
            let mut ids = read(root)?;
            let changed = if suppressed {
                ids.insert(id.clone())
            } else {
                ids.remove(id)
            };
            if changed {
                let mut bytes =
                    serde_json::to_vec(&ids).map_err(|_| RegistryError::InvalidDocument)?;
                if bytes.len() as u64 >= MAX_REGISTRY_BYTES {
                    return Err(RegistryError::Limit);
                }
                bytes.push(b'\n');
                root.write_atomic(FILE, &bytes, 0o600)?;
            }
            Ok(())
        })
    }
}
