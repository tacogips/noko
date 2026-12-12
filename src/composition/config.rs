//! Single configuration file admission, validation, and atomic mutation (D39 §2–§3).
#![forbid(unsafe_code)]

use std::{
    fmt, io,
    path::{Path, PathBuf},
};

use noko_cliargs::config_paths::{
    ConfigFile, ConfigLocation, ConfigPathError, DefaultContainerConfig, ResolvedRuntimePaths,
    is_valid_abs_path, resolve_runtime_paths,
};
use noko_fsafe::{
    FileKind, FsafeError, OwnerCheck, PrivateDirOptions, Root, current_euid, ensure_private_dir,
    read_private, write_private,
};
use noko_sandbox::DefaultContainerOverrides;
use serde::{Deserialize, Serialize};
use toml::Value;

const MAX_CONFIG_BYTES: u64 = 1024 * 1024;

/// Allowlisted dotted keys accepted by `noko config set <key> <value>`.
pub(crate) const ALLOWED_SET_KEYS: [&str; 10] = [
    "paths.database",
    "paths.artifact_root",
    "paths.event_root",
    "paths.web_auth_root",
    "plugin.catalog.url",
    "tools.git_executable",
    "tools.voice_helper_path",
    "sandbox.default_container.profile",
    "sandbox.default_container.runtime",
    "sandbox.default_container.image",
];

/// Optional `[plugin.catalog]` section from `config.toml`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PluginCatalogConfig {
    pub url: Option<String>,
    pub registry_id: Option<String>,
    #[serde(default)]
    pub keys: Vec<String>,
}

/// Admitted runtime configuration anchored to `config.toml` (or defaults when absent).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RuntimeConfig {
    pub paths: ResolvedRuntimePaths,
    pub plugin_catalog: PluginCatalogConfig,
}

impl RuntimeConfig {
    /// Convert the configured `[sandbox.default_container]` section into `noko-sandbox` overrides.
    #[must_use]
    pub fn default_container_overrides(&self) -> DefaultContainerOverrides {
        DefaultContainerOverrides {
            profile: self.paths.default_container.profile.clone(),
            runtime: self.paths.default_container.runtime.clone(),
            image: self.paths.default_container.image.clone(),
        }
    }
}

/// Structured category for a Stage B configuration admission error.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConfigAdmissionErrorKind {
    InsecurePermissions,
    SymlinkOrHardlink,
    Unreadable,
    InvalidUtf8,
    TomlSyntax,
    UnknownField,
    InvalidPath,
    InvalidUrl,
    InvalidDefaultContainer,
}

/// Structured Stage B configuration admission failure.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfigAdmissionError {
    pub kind: ConfigAdmissionErrorKind,
    pub path: PathBuf,
    pub message: String,
}

impl fmt::Display for ConfigAdmissionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "invalid configuration at {}: {}",
            self.path.display(),
            self.message
        )
    }
}

impl std::error::Error for ConfigAdmissionError {}

/// Result of Stage B configuration file admission.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConfigAdmission {
    /// Config file does not exist; deterministic `$HOME` defaults apply.
    AbsentDefaults(RuntimeConfig),
    /// Config file exists and passed all security and schema invariants.
    Valid(RuntimeConfig),
    /// Config file exists (or its path/parent is inadmissible) and failed admission.
    Invalid(ConfigAdmissionError),
}

impl ConfigAdmission {
    /// Return the admitted runtime configuration or fail closed with the admission error.
    pub fn runtime_config(&self) -> Result<&RuntimeConfig, ConfigAdmissionError> {
        match self {
            Self::AbsentDefaults(cfg) | Self::Valid(cfg) => Ok(cfg),
            Self::Invalid(err) => Err(err.clone()),
        }
    }

    /// Whether the config file was present on disk (including invalid/inadmissible leaves).
    #[must_use]
    pub fn file_exists(&self, path: &Path) -> bool {
        match self {
            Self::AbsentDefaults(_) => false,
            Self::Valid(_) => true,
            Self::Invalid(_) => std::fs::symlink_metadata(path).is_ok(),
        }
    }
}

/// Errors produced when atomically writing `config.toml`.
#[derive(Debug, thiserror::Error)]
pub enum ConfigWriteError {
    #[error("configuration file already exists at {0} (pass --force to overwrite)")]
    AlreadyExists(PathBuf),
    #[error("refusing to overwrite inadmissible configuration path {path}: {reason}")]
    InadmissibleTarget { path: PathBuf, reason: String },
    #[error("failed writing configuration at {path}: {reason}")]
    Io { path: PathBuf, reason: String },
}

/// Errors produced by `noko config set <key> <value>`.
#[derive(Debug, thiserror::Error)]
pub enum ConfigSetError {
    /// Usage/value error -> CLI exit code `2`.
    #[error("{0}")]
    Usage(String),
    /// Existing config is corrupt or insecure -> CLI exit code `1`.
    #[error(
        "refusing to mutate invalid configuration ({0}); run `noko config validate` or `noko config init --force`"
    )]
    CorruptExisting(ConfigAdmissionError),
    /// Atomic write failed -> CLI exit code `1`.
    #[error(transparent)]
    Write(#[from] ConfigWriteError),
}

#[derive(Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct PathsTable {
    database: Option<String>,
    artifact_root: Option<String>,
    event_root: Option<String>,
    web_auth_root: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct ToolsTable {
    git_executable: Option<String>,
    voice_helper_path: Option<String>,
}

/// Build the default `$HOME/.config/noko/config.toml` locator.
#[must_use]
pub fn default_location_for_home(home: &Path) -> ConfigLocation {
    ConfigLocation {
        path: home.join(".config/noko/config.toml"),
        source: noko_cliargs::config_paths::ConfigPathSource::Home,
    }
}

/// Stage B admission: inspect and validate `location.path` without creating any files.
#[must_use]
pub fn admit_config(location: &ConfigLocation, home: &Path) -> ConfigAdmission {
    let Some(home_str) = home.to_str() else {
        return ConfigAdmission::Invalid(ConfigAdmissionError {
            kind: ConfigAdmissionErrorKind::InvalidPath,
            path: location.path.clone(),
            message: "HOME is not valid UTF-8".into(),
        });
    };

    // Inspect non-following metadata first so absent files don't fail on missing parent dirs,
    // while dangling symlinks are caught as SymlinkOrHardlink rather than AbsentDefaults.
    match std::fs::symlink_metadata(&location.path) {
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            return match resolve_runtime_paths(home_str, None) {
                Ok(paths) => ConfigAdmission::AbsentDefaults(RuntimeConfig {
                    paths,
                    plugin_catalog: PluginCatalogConfig::default(),
                }),
                Err(err) => ConfigAdmission::Invalid(map_path_error(&location.path, err)),
            };
        }
        Err(err) => {
            return ConfigAdmission::Invalid(ConfigAdmissionError {
                kind: ConfigAdmissionErrorKind::Unreadable,
                path: location.path.clone(),
                message: err.to_string(),
            });
        }
        Ok(meta) if meta.file_type().is_symlink() => {
            return ConfigAdmission::Invalid(ConfigAdmissionError {
                kind: ConfigAdmissionErrorKind::SymlinkOrHardlink,
                path: location.path.clone(),
                message: "configuration path must not be a symbolic link".into(),
            });
        }
        Ok(_) => {}
    }

    let check = OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    let bytes = match read_private(&location.path, MAX_CONFIG_BYTES, &check) {
        Ok(bytes) => bytes,
        Err(err) => {
            return ConfigAdmission::Invalid(map_fsafe_error(&location.path, err));
        }
    };
    let text = match String::from_utf8(bytes) {
        Ok(text) => text,
        Err(err) => {
            return ConfigAdmission::Invalid(ConfigAdmissionError {
                kind: ConfigAdmissionErrorKind::InvalidUtf8,
                path: location.path.clone(),
                message: format!("configuration file is not valid UTF-8: {err}"),
            });
        }
    };
    match parse_and_validate_toml(&text, &location.path, home_str) {
        Ok(cfg) => ConfigAdmission::Valid(cfg),
        Err(err) => ConfigAdmission::Invalid(err),
    }
}

/// Parse TOML text and validate all D39-owned tables and path/URL/container invariants.
pub fn parse_and_validate_toml(
    text: &str,
    path: &Path,
    home_str: &str,
) -> Result<RuntimeConfig, ConfigAdmissionError> {
    let value: Value = toml::from_str(text).map_err(|err| ConfigAdmissionError {
        kind: ConfigAdmissionErrorKind::TomlSyntax,
        path: path.to_path_buf(),
        message: err.to_string(),
    })?;
    let Some(root) = value.as_table() else {
        return Err(ConfigAdmissionError {
            kind: ConfigAdmissionErrorKind::TomlSyntax,
            path: path.to_path_buf(),
            message: "configuration root must be a TOML table".into(),
        });
    };

    let paths_table: PathsTable = match root.get("paths") {
        Some(v) => deserialize_strict_table(v, path, "paths")?,
        None => PathsTable::default(),
    };
    let tools_table: ToolsTable = match root.get("tools") {
        Some(v) => deserialize_strict_table(v, path, "tools")?,
        None => ToolsTable::default(),
    };
    let plugin_catalog: PluginCatalogConfig = match root
        .get("plugin")
        .and_then(Value::as_table)
        .and_then(|t| t.get("catalog"))
    {
        Some(v) => deserialize_strict_table(v, path, "plugin.catalog")?,
        None => PluginCatalogConfig::default(),
    };
    let default_container: DefaultContainerConfig = match root
        .get("sandbox")
        .and_then(Value::as_table)
        .and_then(|t| t.get("default_container"))
    {
        Some(v) => deserialize_strict_table(v, path, "sandbox.default_container")?,
        None => DefaultContainerConfig::default(),
    };

    validate_default_container(&default_container, path)?;

    let cfg_file = ConfigFile {
        database: paths_table.database,
        artifact_root: paths_table.artifact_root,
        event_root: paths_table.event_root,
        web_auth_root: paths_table.web_auth_root,
        plugin_catalog_url: plugin_catalog.url.clone(),
        git_executable: tools_table.git_executable,
        voice_helper_path: tools_table.voice_helper_path,
        default_container,
    };

    let resolved = resolve_runtime_paths(home_str, Some(&cfg_file))
        .map_err(|err| map_path_error(path, err))?;

    validate_resolved_paths(&resolved, path)?;

    Ok(RuntimeConfig {
        paths: resolved,
        plugin_catalog,
    })
}

fn deserialize_strict_table<T: for<'de> Deserialize<'de>>(
    value: &Value,
    path: &Path,
    section: &str,
) -> Result<T, ConfigAdmissionError> {
    if !value.is_table() {
        return Err(ConfigAdmissionError {
            kind: ConfigAdmissionErrorKind::TomlSyntax,
            path: path.to_path_buf(),
            message: format!("[{section}] must be a TOML table"),
        });
    }
    value.clone().try_into::<T>().map_err(|err| {
        let message = err.to_string();
        let kind = if message.contains("unknown field") {
            ConfigAdmissionErrorKind::UnknownField
        } else {
            ConfigAdmissionErrorKind::TomlSyntax
        };
        ConfigAdmissionError {
            kind,
            path: path.to_path_buf(),
            message: format!("invalid [{section}]: {message}"),
        }
    })
}

fn validate_default_container(
    cfg: &DefaultContainerConfig,
    path: &Path,
) -> Result<(), ConfigAdmissionError> {
    if let Some(profile) = &cfg.profile
        && (profile.is_empty() || profile.chars().any(char::is_whitespace))
    {
        return Err(ConfigAdmissionError {
            kind: ConfigAdmissionErrorKind::InvalidDefaultContainer,
            path: path.to_path_buf(),
            message:
                "sandbox.default_container.profile must be a non-empty name without whitespace"
                    .into(),
        });
    }
    if let Some(image) = &cfg.image
        && (image.is_empty() || image.chars().any(char::is_whitespace))
    {
        return Err(ConfigAdmissionError {
            kind: ConfigAdmissionErrorKind::InvalidDefaultContainer,
            path: path.to_path_buf(),
            message: "sandbox.default_container.image must be a non-empty image reference without whitespace".into(),
        });
    }
    if let Some(runtime) = &cfg.runtime
        && !matches!(runtime.as_str(), "apple-container" | "docker" | "podman")
    {
        return Err(ConfigAdmissionError {
            kind: ConfigAdmissionErrorKind::InvalidDefaultContainer,
            path: path.to_path_buf(),
            message: format!(
                "sandbox.default_container.runtime must be one of apple-container, docker, podman (got '{runtime}')"
            ),
        });
    }
    Ok(())
}

fn validate_resolved_paths(
    resolved: &ResolvedRuntimePaths,
    path: &Path,
) -> Result<(), ConfigAdmissionError> {
    let db = &resolved.database;
    let has_valid_parent = db
        .parent()
        .is_some_and(|p| p != Path::new("") && p != Path::new("/"));
    if !has_valid_parent || db.file_name().is_none() {
        return Err(ConfigAdmissionError {
            kind: ConfigAdmissionErrorKind::InvalidPath,
            path: path.to_path_buf(),
            message: format!(
                "paths.database must have a non-root parent directory and filename: {}",
                db.display()
            ),
        });
    }
    if matches!(std::fs::symlink_metadata(db), Ok(meta) if meta.is_dir()) {
        return Err(ConfigAdmissionError {
            kind: ConfigAdmissionErrorKind::InvalidPath,
            path: path.to_path_buf(),
            message: format!(
                "paths.database must not point to a directory: {}",
                db.display()
            ),
        });
    }

    for (field, dir_path, reject_regular_file) in [
        ("paths.artifact_root", &resolved.artifact_root, true),
        ("paths.event_root", &resolved.event_root, true),
        ("paths.web_auth_root", &resolved.web_auth_root, false),
    ] {
        if dir_path == Path::new("/") {
            return Err(ConfigAdmissionError {
                kind: ConfigAdmissionErrorKind::InvalidPath,
                path: path.to_path_buf(),
                message: format!("{field} must not be '/'"),
            });
        }
        if reject_regular_file
            && matches!(std::fs::symlink_metadata(dir_path), Ok(meta) if meta.is_file())
        {
            return Err(ConfigAdmissionError {
                kind: ConfigAdmissionErrorKind::InvalidPath,
                path: path.to_path_buf(),
                message: format!(
                    "{field} must not point to an existing file: {}",
                    dir_path.display()
                ),
            });
        }
    }
    Ok(())
}

fn map_path_error(path: &Path, err: ConfigPathError) -> ConfigAdmissionError {
    let kind = match err {
        ConfigPathError::InvalidUrl { .. } => ConfigAdmissionErrorKind::InvalidUrl,
        ConfigPathError::InvalidDefaultContainer(_) => {
            ConfigAdmissionErrorKind::InvalidDefaultContainer
        }
        ConfigPathError::InvalidAbsolutePath { .. }
        | ConfigPathError::InvalidXdgConfigHome(_)
        | ConfigPathError::MissingOrInvalidHome => ConfigAdmissionErrorKind::InvalidPath,
    };
    ConfigAdmissionError {
        kind,
        path: path.to_path_buf(),
        message: err.to_string(),
    }
}

fn map_fsafe_error(path: &Path, err: FsafeError) -> ConfigAdmissionError {
    let kind = match &err {
        FsafeError::PermissiveMode | FsafeError::NotOwner => {
            ConfigAdmissionErrorKind::InsecurePermissions
        }
        FsafeError::Symlink | FsafeError::HardLinked | FsafeError::NotRegular => {
            ConfigAdmissionErrorKind::SymlinkOrHardlink
        }
        _ => ConfigAdmissionErrorKind::Unreadable,
    };
    ConfigAdmissionError {
        kind,
        path: path.to_path_buf(),
        message: err.to_string(),
    }
}

/// Render the documented default `config.toml` template anchored to `home`.
#[must_use]
pub fn default_config_template(home: &Path) -> String {
    let base = home.join(".noko/nokoapp");
    let database = base.join("sessions/runtime-message-log.sqlite");
    let artifact_root = base.join("artifacts");
    let event_root = base.join("events");
    let web_auth_root = home.join(".noko/web-auth");
    format!(
        "# Noko configuration (mode 0600)\n\
         \n\
         [paths]\n\
         database = {}\n\
         artifact_root = {}\n\
         event_root = {}\n\
         web_auth_root = {}\n",
        toml::Value::String(database.display().to_string()),
        toml::Value::String(artifact_root.display().to_string()),
        toml::Value::String(event_root.display().to_string()),
        toml::Value::String(web_auth_root.display().to_string()),
    )
}

/// Atomically write `content` to `location.path` with mode `0600`.
///
/// Refuses symlinks, non-regular leaves, multi-hardlink targets, wrong owners, and unsafe
/// parents even when `force == true`, leaving any symlink and its target untouched.
pub fn write_config_atomic(
    location: &ConfigLocation,
    content: &str,
    force: bool,
) -> Result<(), ConfigWriteError> {
    let path = &location.path;
    let Some(parent) = path.parent() else {
        return Err(ConfigWriteError::InadmissibleTarget {
            path: path.clone(),
            reason: "missing parent directory".into(),
        });
    };
    let Some(leaf) = path.file_name().and_then(|s| s.to_str()) else {
        return Err(ConfigWriteError::InadmissibleTarget {
            path: path.clone(),
            reason: "invalid filename".into(),
        });
    };

    ensure_private_dir(parent, &PrivateDirOptions::default()).map_err(|err| {
        ConfigWriteError::InadmissibleTarget {
            path: path.clone(),
            reason: format!("unsafe parent directory: {err}"),
        }
    })?;

    let parent_root =
        Root::open(parent, false, None).map_err(|err| ConfigWriteError::InadmissibleTarget {
            path: path.clone(),
            reason: format!("unsafe parent directory: {err}"),
        })?;

    match parent_root.stat_at(leaf) {
        Ok(stat) => {
            if stat.info.kind != FileKind::Regular
                || stat.info.nlink != 1
                || stat.info.uid != current_euid()
            {
                return Err(ConfigWriteError::InadmissibleTarget {
                    path: path.clone(),
                    reason: "target must be an owner-owned single-link regular file".into(),
                });
            }
            if !force {
                return Err(ConfigWriteError::AlreadyExists(path.clone()));
            }
        }
        Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => {}
        Err(err) => {
            return Err(ConfigWriteError::InadmissibleTarget {
                path: path.clone(),
                reason: err.to_string(),
            });
        }
    }

    write_private(path, content.as_bytes()).map_err(|err| match err {
        FsafeError::Symlink
        | FsafeError::NotRegular
        | FsafeError::NotOwner
        | FsafeError::HardLinked
        | FsafeError::PermissiveMode
        | FsafeError::SpecialFile
        | FsafeError::NotDirectory => ConfigWriteError::InadmissibleTarget {
            path: path.clone(),
            reason: err.to_string(),
        },
        other => ConfigWriteError::Io {
            path: path.clone(),
            reason: other.to_string(),
        },
    })
}

/// Atomically set a single allowlisted dotted key in `config.toml`.
pub fn set_config_key(
    location: &ConfigLocation,
    home: &Path,
    key: &str,
    value: &str,
) -> Result<RuntimeConfig, ConfigSetError> {
    if !ALLOWED_SET_KEYS.contains(&key) {
        return Err(ConfigSetError::Usage(format!(
            "unknown configuration key '{key}'; allowed keys: {}",
            ALLOWED_SET_KEYS.join(", ")
        )));
    }
    let home_str = home
        .to_str()
        .ok_or_else(|| ConfigSetError::Usage("HOME is not valid UTF-8".into()))?;

    let admission = admit_config(location, home);
    let mut table = match admission {
        ConfigAdmission::AbsentDefaults(_) => toml::map::Map::new(),
        ConfigAdmission::Valid(_) => {
            let check = OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            };
            let bytes = read_private(&location.path, MAX_CONFIG_BYTES, &check).map_err(|err| {
                ConfigSetError::CorruptExisting(map_fsafe_error(&location.path, err))
            })?;
            let text = String::from_utf8(bytes).map_err(|err| {
                ConfigSetError::CorruptExisting(ConfigAdmissionError {
                    kind: ConfigAdmissionErrorKind::InvalidUtf8,
                    path: location.path.clone(),
                    message: err.to_string(),
                })
            })?;
            let parsed: Value = toml::from_str(&text).map_err(|err| {
                ConfigSetError::CorruptExisting(ConfigAdmissionError {
                    kind: ConfigAdmissionErrorKind::TomlSyntax,
                    path: location.path.clone(),
                    message: err.to_string(),
                })
            })?;
            match parsed {
                Value::Table(map) => map,
                _ => {
                    return Err(ConfigSetError::CorruptExisting(ConfigAdmissionError {
                        kind: ConfigAdmissionErrorKind::TomlSyntax,
                        path: location.path.clone(),
                        message: "configuration root must be a TOML table".into(),
                    }));
                }
            }
        }
        ConfigAdmission::Invalid(err) => return Err(ConfigSetError::CorruptExisting(err)),
    };

    let clear = value.is_empty();
    let required_path_key = matches!(
        key,
        "paths.database" | "paths.artifact_root" | "paths.event_root" | "paths.web_auth_root"
    );
    if clear && required_path_key {
        return Err(ConfigSetError::Usage(format!(
            "'{key}' requires a valid absolute path and cannot be cleared with an empty value"
        )));
    }
    if !clear
        && matches!(
            key,
            "paths.database"
                | "paths.artifact_root"
                | "paths.event_root"
                | "paths.web_auth_root"
                | "tools.git_executable"
                | "tools.voice_helper_path"
        )
        && !is_valid_abs_path(value)
    {
        return Err(ConfigSetError::Usage(format!(
            "invalid absolute path for '{key}': {value}"
        )));
    }

    let segments: Vec<&str> = key.split('.').collect();
    apply_dotted_key(
        &mut table,
        &segments,
        if clear { None } else { Some(value) },
    )
    .map_err(ConfigSetError::Usage)?;

    let rendered = toml::to_string_pretty(&Value::Table(table))
        .map_err(|err| ConfigSetError::Usage(format!("failed rendering TOML: {err}")))?;

    let validated = parse_and_validate_toml(&rendered, &location.path, home_str)
        .map_err(|err| ConfigSetError::Usage(err.message))?;

    write_config_atomic(location, &rendered, true)?;
    Ok(validated)
}

fn apply_dotted_key(
    root: &mut toml::map::Map<String, Value>,
    segments: &[&str],
    value: Option<&str>,
) -> Result<(), String> {
    let Some((first, rest)) = segments.split_first() else {
        return Err("empty configuration key".into());
    };
    if rest.is_empty() {
        match value {
            Some(v) => {
                root.insert((*first).to_owned(), Value::String(v.to_owned()));
            }
            None => {
                root.remove(*first);
            }
        }
        return Ok(());
    }
    if value.is_none() {
        if let Some(Value::Table(child)) = root.get_mut(*first) {
            apply_dotted_key(child, rest, None)?;
        }
        return Ok(());
    }
    let entry = root
        .entry((*first).to_owned())
        .or_insert_with(|| Value::Table(toml::map::Map::new()));
    let Value::Table(child) = entry else {
        return Err(format!("'{first}' is not a TOML table"));
    };
    apply_dotted_key(child, rest, value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_cliargs::config_paths::ConfigPathSource;
    use std::os::unix::fs::{PermissionsExt, symlink};

    fn loc(dir: &Path) -> ConfigLocation {
        ConfigLocation {
            path: dir.join("noko/config.toml"),
            source: ConfigPathSource::Xdg,
        }
    }

    #[test]
    fn absent_config_returns_defaults_without_creating_files() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let location = loc(&root);
        let admission = admit_config(&location, &root);
        assert!(matches!(admission, ConfigAdmission::AbsentDefaults(_)));
        assert!(!location.path.exists());
    }

    #[test]
    fn admit_rejects_malformed_unknown_key_loose_mode_and_symlink() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let location = loc(&root);
        ensure_private_dir(
            location.path.parent().unwrap(),
            &PrivateDirOptions::default(),
        )
        .unwrap();

        // Malformed TOML
        write_private(&location.path, b"[paths\nbad").unwrap();
        assert!(matches!(
            admit_config(&location, &root),
            ConfigAdmission::Invalid(ConfigAdmissionError {
                kind: ConfigAdmissionErrorKind::TomlSyntax,
                ..
            })
        ));

        // Unknown field in D39 table
        write_private(&location.path, b"[paths]\nunknown = '/tmp/x'\n").unwrap();
        assert!(matches!(
            admit_config(&location, &root),
            ConfigAdmission::Invalid(ConfigAdmissionError {
                kind: ConfigAdmissionErrorKind::UnknownField,
                ..
            })
        ));

        // Loose mode 0644
        write_private(
            &location.path,
            b"[paths]\ndatabase = '/tmp/a/noko.sqlite'\n",
        )
        .unwrap();
        std::fs::set_permissions(&location.path, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(matches!(
            admit_config(&location, &root),
            ConfigAdmission::Invalid(ConfigAdmissionError {
                kind: ConfigAdmissionErrorKind::InsecurePermissions,
                ..
            })
        ));

        // Symlink leaf
        std::fs::remove_file(&location.path).unwrap();
        let target = root.join("real.toml");
        std::fs::write(&target, b"[paths]\n").unwrap();
        symlink(&target, &location.path).unwrap();
        assert!(matches!(
            admit_config(&location, &root),
            ConfigAdmission::Invalid(ConfigAdmissionError {
                kind: ConfigAdmissionErrorKind::SymlinkOrHardlink,
                ..
            })
        ));
    }

    #[test]
    fn init_force_replaces_loose_regular_file_and_refuses_symlink() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let location = loc(&root);
        ensure_private_dir(
            location.path.parent().unwrap(),
            &PrivateDirOptions::default(),
        )
        .unwrap();

        // Loose corrupt file replaced with force=true
        std::fs::write(&location.path, b"not valid toml").unwrap();
        std::fs::set_permissions(&location.path, std::fs::Permissions::from_mode(0o644)).unwrap();
        let template = default_config_template(&root);
        write_config_atomic(&location, &template, true).unwrap();
        assert!(matches!(
            admit_config(&location, &root),
            ConfigAdmission::Valid(_)
        ));

        // Symlink refused even with force=true, leaving target untouched
        std::fs::remove_file(&location.path).unwrap();
        let target = root.join("untouched.toml");
        std::fs::write(&target, b"original-target").unwrap();
        symlink(&target, &location.path).unwrap();
        assert!(matches!(
            write_config_atomic(&location, &template, true),
            Err(ConfigWriteError::InadmissibleTarget { .. })
        ));
        assert!(
            location
                .path
                .symlink_metadata()
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(std::fs::read(&target).unwrap(), b"original-target");
    }

    #[test]
    fn set_config_key_preserves_other_sections_and_validates() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let location = loc(&root);
        ensure_private_dir(
            location.path.parent().unwrap(),
            &PrivateDirOptions::default(),
        )
        .unwrap();
        write_private(&location.path, b"[media.tools]\ncontainer = 'media'\n").unwrap();

        let updated =
            set_config_key(&location, &root, "paths.database", "/tmp/x/noko.sqlite").unwrap();
        assert_eq!(updated.paths.database, PathBuf::from("/tmp/x/noko.sqlite"));
        let raw = std::fs::read_to_string(&location.path).unwrap();
        assert!(raw.contains("[media.tools]"));
        assert!(raw.contains("container = \"media\"") || raw.contains("container = 'media'"));

        // Invalid relative path rejected with Usage error
        assert!(matches!(
            set_config_key(&location, &root, "paths.database", "relative.db"),
            Err(ConfigSetError::Usage(_))
        ));

        // Corrupt existing file refused with CorruptExisting
        write_private(&location.path, b"bad = [").unwrap();
        assert!(matches!(
            set_config_key(&location, &root, "paths.database", "/tmp/y/noko.sqlite"),
            Err(ConfigSetError::CorruptExisting(_))
        ));
    }
}
