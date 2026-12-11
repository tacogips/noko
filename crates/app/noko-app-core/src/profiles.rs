//! Profile location and legacy installation diagnostics.
use crate::error::HostPathError;
use serde::Deserialize;
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default, deny_unknown_fields)]
pub struct Settings {
    pub vendor: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default, deny_unknown_fields)]
pub struct Profile {
    pub name: Option<String>,
    pub settings: Settings,
}

/// Load TOML profiles exclusively from the app root.
pub fn load_profiles(app_root: &Path) -> Result<BTreeMap<String, Profile>, HostPathError> {
    let dir = profiles_dir(app_root);
    let root = match noko_fsafe::Root::open(&dir, true, None) {
        Ok(root) => root,
        Err(noko_fsafe::FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            return Ok(BTreeMap::new());
        }
        Err(err) => return Err(err.into()),
    };
    let mut profiles = BTreeMap::new();
    for name in root.names_at("")? {
        if let Some(stem) = name.strip_suffix(".toml") {
            if root.stat_at(&name)?.info.kind != noko_fsafe::FileKind::Regular {
                continue;
            }
            let bytes = root.read_file(&name, 1024 * 1024)?;
            let text = std::str::from_utf8(&bytes)
                .map_err(|err| std::io::Error::new(std::io::ErrorKind::InvalidData, err))?;
            profiles.insert(stem.to_owned(), toml::from_str(text)?);
        }
    }
    Ok(profiles)
}
/// The only profile directory consulted by the host.
pub fn profiles_dir(app_root: &Path) -> PathBuf {
    app_root.join("profiles")
}
/// Detect a legacy directory for diagnostic reporting only.
pub fn legacy_dir_present(home: &Path) -> bool {
    home.join(".riela").is_dir()
}
