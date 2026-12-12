//! Owner-controlled configuration for plugin executable admission.
use std::path::{Path, PathBuf};

#[cfg(test)]
pub(crate) fn binary_directory(home: &Path) -> Result<Option<PathBuf>, &'static str> {
    binary_directory_at(&home.join(".config/noko/config.toml"))
}

pub(crate) fn binary_directory_at(config_path: &Path) -> Result<Option<PathBuf>, &'static str> {
    const ERROR: &str = "invalid plugin configuration";
    let check = noko_fsafe::OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    let bytes = match noko_fsafe::read_private(config_path, 1024 * 1024, &check) {
        Ok(bytes) => bytes,
        Err(noko_fsafe::FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            return Ok(None);
        }
        Err(_) => return Err(ERROR),
    };
    let text = std::str::from_utf8(&bytes).map_err(|_| ERROR)?;
    let config: toml::Value = toml::from_str(text).map_err(|_| ERROR)?;
    let Some(plugin) = config.get("plugin") else {
        return Ok(None);
    };
    let plugin = plugin.as_table().ok_or(ERROR)?;
    let Some(value) = plugin.get("binary_directory") else {
        return Ok(None);
    };
    let path = value
        .as_str()
        .filter(|value| !value.is_empty())
        .ok_or(ERROR)?;
    let path = PathBuf::from(path);
    if !path.is_absolute() {
        return Err(ERROR);
    }
    Ok(Some(path))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn reads_private_config_and_rejects_invalid_inputs() {
        let home = tempfile::tempdir().unwrap();
        assert_eq!(binary_directory(home.path()).unwrap(), None);
        let dir = home.path().join(".config/noko");
        std::fs::create_dir_all(&dir).unwrap();
        let config = dir.join("config.toml");
        let write = |text: &str, mode| {
            std::fs::write(&config, text).unwrap();
            std::fs::set_permissions(&config, std::fs::Permissions::from_mode(mode)).unwrap();
        };
        write("[plugin]\nbinary_directory = '/opt/noko/bin'\n", 0o600);
        assert_eq!(
            binary_directory(home.path()).unwrap(),
            Some(PathBuf::from("/opt/noko/bin"))
        );
        for text in [
            "[plugin",
            "plugin = 3",
            "[plugin]\nbinary_directory = 3",
            "[plugin]\nbinary_directory = 'relative'",
        ] {
            write(text, 0o600);
            assert!(binary_directory(home.path()).is_err());
        }
        write("[plugin]\nbinary_directory = '/opt/noko/bin'", 0o644);
        assert!(binary_directory(home.path()).is_err());
        std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
        std::fs::hard_link(&config, dir.join("other")).unwrap();
        assert!(binary_directory(home.path()).is_err());
    }
}
