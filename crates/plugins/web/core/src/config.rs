//! Configuration operations with caller-supplied environment values.
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

/// Configuration errors.
#[derive(Debug, thiserror::Error)]
pub enum ConfigError {
    #[error("configuration path is unavailable")]
    MissingPath,
    #[error("invalid configuration path")]
    InvalidPath,
    #[error(transparent)]
    File(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}

/// Resolve explicit path, compatibility environment, then the user's default path.
pub fn resolve_path(
    explicit: Option<&Path>,
    env: &BTreeMap<String, String>,
) -> Result<PathBuf, ConfigError> {
    if let Some(path) = explicit {
        return Ok(path.to_path_buf());
    }
    if let Some(path) = env.get("WEB_GATEWAY_CONFIG").filter(|v| !v.is_empty()) {
        return Ok(path.into());
    }
    env.get("HOME")
        .filter(|v| !v.is_empty())
        .map(|v| Path::new(v).join(".config/web-gateway/config.json"))
        .ok_or(ConfigError::MissingPath)
}

/// Load a bounded JSON configuration from a safely opened regular file.
pub fn load(path: &Path) -> Result<serde_json::Value, ConfigError> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let leaf = path
        .file_name()
        .and_then(|v| v.to_str())
        .ok_or(ConfigError::InvalidPath)?;
    let root = noko_fsafe::Root::open(parent, false, None)?;
    Ok(serde_json::from_slice(
        &root.read_file(leaf, 8 * 1024 * 1024)?,
    )?)
}

/// Initialize a private configuration, refusing an existing destination unless forced.
pub fn init(path: &Path, force: bool) -> Result<(), ConfigError> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let leaf = path
        .file_name()
        .and_then(|v| v.to_str())
        .ok_or(ConfigError::InvalidPath)?;
    #[cfg(target_os = "macos")]
    let options = noko_fsafe::PrivateDirOptions {
        allow_root_owned_symlinks: vec![PathBuf::from("/tmp"), PathBuf::from("/var")],
    };
    #[cfg(not(target_os = "macos"))]
    let options = noko_fsafe::PrivateDirOptions::default();
    noko_fsafe::ensure_private_dir(parent, &options)?;
    let root = noko_fsafe::Root::open(parent, false, None)?;
    if force {
        root.write_atomic(leaf, b"{}\n", 0o600)?;
    } else {
        let temp = format!(".noko-config-{}", uuid::Uuid::new_v4());
        root.write_atomic(&temp, b"{}\n", 0o600)?;
        let result = root.rename_exclusive(&temp, leaf);
        if result.is_err() {
            let _ = std::fs::remove_file(parent.join(&temp));
        }
        result?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn precedence_and_private_exclusive_init() {
        let tmp = tempfile::tempdir().unwrap();
        let p = tmp.path().join("private/config.json");
        let mut env = BTreeMap::new();
        env.insert("HOME".into(), tmp.path().to_string_lossy().into_owned());
        env.insert("WEB_GATEWAY_CONFIG".into(), "environment.json".into());
        assert_eq!(resolve_path(Some(&p), &env).unwrap(), p);
        assert_eq!(
            resolve_path(None, &env).unwrap(),
            PathBuf::from("environment.json")
        );
        init(&p, false).unwrap();
        assert!(init(&p, false).is_err());
        assert_eq!(load(&p).unwrap(), serde_json::json!({}));
        init(&p, true).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&p).unwrap().permissions().mode() & 0o777,
                0o600
            );
            assert_eq!(
                std::fs::metadata(p.parent().unwrap())
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o700
            );
        }
    }
}
