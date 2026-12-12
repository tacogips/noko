//! Pure configuration location and runtime path resolution.

#![forbid(unsafe_code)]

use std::path::PathBuf;

/// Invalid locator or runtime configuration.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ConfigPathError {
    /// A nonempty XDG configuration home is invalid.
    #[error("invalid XDG_CONFIG_HOME: {0}")]
    InvalidXdgConfigHome(String),
    /// The home directory is absent or invalid.
    #[error("missing or invalid home directory")]
    MissingOrInvalidHome,
    /// A configured path is not a valid absolute path.
    #[error("invalid absolute path for {field}: {value}")]
    InvalidAbsolutePath { field: &'static str, value: String },
    /// The catalog URL is invalid.
    #[error("invalid URL for {field}: {value}")]
    InvalidUrl { field: &'static str, value: String },
    /// The configured container runtime is invalid.
    #[error("invalid default container: {0}")]
    InvalidDefaultContainer(String),
}

/// Source used to locate the configuration file.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ConfigPathSource {
    /// XDG_CONFIG_HOME supplied the base directory.
    Xdg,
    /// HOME supplied the base directory.
    Home,
}

/// Resolved configuration location and its source.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct ConfigLocation {
    pub path: PathBuf,
    pub source: ConfigPathSource,
}

/// Optional default container selection.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DefaultContainerConfig {
    pub profile: Option<String>,
    pub runtime: Option<String>,
    pub image: Option<String>,
}

/// Path-related overrides extracted from the configuration file.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct ConfigFile {
    pub database: Option<String>,
    pub artifact_root: Option<String>,
    pub event_root: Option<String>,
    pub web_auth_root: Option<String>,
    pub plugin_catalog_url: Option<String>,
    pub git_executable: Option<String>,
    pub voice_helper_path: Option<String>,
    pub default_container: DefaultContainerConfig,
}

/// Validated runtime paths and optional service settings.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct ResolvedRuntimePaths {
    pub database: PathBuf,
    pub artifact_root: PathBuf,
    pub event_root: PathBuf,
    pub web_auth_root: PathBuf,
    pub plugin_catalog_url: Option<String>,
    pub git_executable: Option<PathBuf>,
    pub voice_helper_path: Option<PathBuf>,
    pub default_container: DefaultContainerConfig,
}

/// Check the platform-independent absolute path syntax used by the configuration model.
#[must_use]
pub fn is_valid_abs_path(p: &str) -> bool {
    p.starts_with('/') && !p.contains(['\0', '\\']) && !p.split('/').any(|part| part == "..")
}

/// Resolve the config locator from caller-supplied environment values.
pub fn resolve_config_path(
    xdg_config_home: Option<&str>,
    home: Option<&str>,
) -> Result<ConfigLocation, ConfigPathError> {
    if let Some(xdg) = xdg_config_home.filter(|value| !value.is_empty()) {
        if !is_valid_abs_path(xdg) {
            return Err(ConfigPathError::InvalidXdgConfigHome(xdg.to_owned()));
        }
        return Ok(ConfigLocation {
            path: PathBuf::from(xdg).join("noko/config.toml"),
            source: ConfigPathSource::Xdg,
        });
    }
    let home = home
        .filter(|value| is_valid_abs_path(value))
        .ok_or(ConfigPathError::MissingOrInvalidHome)?;
    Ok(ConfigLocation {
        path: PathBuf::from(home).join(".config/noko/config.toml"),
        source: ConfigPathSource::Home,
    })
}

fn override_path(
    value: Option<&str>,
    field: &'static str,
) -> Result<Option<PathBuf>, ConfigPathError> {
    value
        .map(|value| {
            if is_valid_abs_path(value) {
                Ok(PathBuf::from(value))
            } else {
                Err(ConfigPathError::InvalidAbsolutePath {
                    field,
                    value: value.to_owned(),
                })
            }
        })
        .transpose()
}

fn valid_catalog_url(value: &str) -> bool {
    if value
        .chars()
        .any(|c| c.is_whitespace() || c.is_control() || c == '\\')
    {
        return false;
    }
    let (secure, rest) = if let Some(rest) = value.strip_prefix("https://") {
        (true, rest)
    } else if let Some(rest) = value.strip_prefix("http://") {
        (false, rest)
    } else {
        return false;
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    let (host, port, valid_host) = if let Some(rest) = authority.strip_prefix('[') {
        let Some(end) = rest.find(']') else {
            return false;
        };
        let address = &rest[..end];
        (
            address,
            &rest[end + 1..],
            address.parse::<std::net::Ipv6Addr>().is_ok(),
        )
    } else {
        let end = authority.find(':').unwrap_or(authority.len());
        let host = &authority[..end];
        let valid = !host.is_empty()
            && host.len() <= 253
            && host.trim_end_matches('.').split('.').all(|label| {
                !label.is_empty()
                    && label.len() <= 63
                    && !label.starts_with('-')
                    && !label.ends_with('-')
                    && label
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || c == b'-')
            });
        let valid = valid
            && (!host.bytes().all(|c| c.is_ascii_digit() || c == b'.')
                || host.parse::<std::net::Ipv4Addr>().is_ok());
        (host, &authority[end..], valid)
    };
    if !valid_host
        || (!port.is_empty()
            && (!port.starts_with(':')
                || port[1..].is_empty()
                || !port[1..].bytes().all(|c| c.is_ascii_digit())
                || port[1..].parse::<u16>().is_err()))
    {
        return false;
    }
    secure
        || host == "127.0.0.1"
        || host.eq_ignore_ascii_case("localhost")
        || host
            .parse::<std::net::Ipv6Addr>()
            .is_ok_and(|ip| ip.is_loopback())
}

/// Resolve runtime paths without reading the environment or filesystem.
pub fn resolve_runtime_paths(
    home: &str,
    cfg: Option<&ConfigFile>,
) -> Result<ResolvedRuntimePaths, ConfigPathError> {
    if !is_valid_abs_path(home) {
        return Err(ConfigPathError::MissingOrInvalidHome);
    }
    let default_cfg = ConfigFile::default();
    let cfg = cfg.unwrap_or(&default_cfg);
    if let Some(url) = &cfg.plugin_catalog_url
        && !valid_catalog_url(url)
    {
        return Err(ConfigPathError::InvalidUrl {
            field: "plugin.catalog.url",
            value: url.clone(),
        });
    }
    if let Some(runtime) = &cfg.default_container.runtime
        && !matches!(runtime.as_str(), "docker" | "podman" | "apple-container")
    {
        return Err(ConfigPathError::InvalidDefaultContainer(runtime.clone()));
    }
    let base = PathBuf::from(home).join(".noko/nokoapp");
    Ok(ResolvedRuntimePaths {
        database: override_path(cfg.database.as_deref(), "paths.database")?
            .unwrap_or_else(|| base.join("sessions/runtime-message-log.sqlite")),
        artifact_root: override_path(cfg.artifact_root.as_deref(), "paths.artifact_root")?
            .unwrap_or_else(|| base.join("artifacts")),
        event_root: override_path(cfg.event_root.as_deref(), "paths.event_root")?
            .unwrap_or_else(|| base.join("events")),
        web_auth_root: override_path(cfg.web_auth_root.as_deref(), "paths.web_auth_root")?
            .unwrap_or_else(|| PathBuf::from(home).join(".noko/web-auth")),
        plugin_catalog_url: cfg.plugin_catalog_url.clone(),
        git_executable: override_path(cfg.git_executable.as_deref(), "tools.git_executable")?,
        voice_helper_path: override_path(
            cfg.voice_helper_path.as_deref(),
            "tools.voice_helper_path",
        )?,
        default_container: cfg.default_container.clone(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_paths_locator() {
        let home = Some("/Users/alice");
        assert_eq!(
            resolve_config_path(Some("/tmp/xdg/"), home).unwrap(),
            ConfigLocation {
                path: "/tmp/xdg/noko/config.toml".into(),
                source: ConfigPathSource::Xdg
            }
        );
        for xdg in [None, Some("")] {
            assert_eq!(
                resolve_config_path(xdg, home).unwrap(),
                ConfigLocation {
                    path: "/Users/alice/.config/noko/config.toml".into(),
                    source: ConfigPathSource::Home
                }
            );
        }
        for xdg in ["relative/xdg", "/tmp/../escape", "/tmp/\0bad"] {
            assert!(matches!(
                resolve_config_path(Some(xdg), home),
                Err(ConfigPathError::InvalidXdgConfigHome(_))
            ));
        }
        for invalid in [None, Some("relative")] {
            assert_eq!(
                resolve_config_path(None, invalid),
                Err(ConfigPathError::MissingOrInvalidHome)
            );
        }
    }

    #[test]
    fn config_paths_defaults_and_overrides() {
        let paths = resolve_runtime_paths("/Users/alice", None).unwrap();
        assert_eq!(
            paths.database,
            PathBuf::from("/Users/alice/.noko/nokoapp/sessions/runtime-message-log.sqlite")
        );
        assert_eq!(
            paths.artifact_root,
            PathBuf::from("/Users/alice/.noko/nokoapp/artifacts")
        );
        assert_eq!(
            paths.event_root,
            PathBuf::from("/Users/alice/.noko/nokoapp/events")
        );
        assert_eq!(
            paths.web_auth_root,
            PathBuf::from("/Users/alice/.noko/web-auth")
        );
        let cfg = ConfigFile {
            database: Some("/tmp/app..data/noko.sqlite".into()),
            ..Default::default()
        };
        assert_eq!(
            resolve_runtime_paths("/Users/alice", Some(&cfg))
                .unwrap()
                .database,
            PathBuf::from("/tmp/app..data/noko.sqlite")
        );
    }

    #[test]
    fn config_paths_reject_invalid_overrides() {
        for invalid in [
            "relative",
            "/tmp/../escape",
            "",
            "/tmp/\\escape",
            "/tmp/\0bad",
        ] {
            for field in 0..6 {
                let mut cfg = ConfigFile::default();
                let target = match field {
                    0 => &mut cfg.database,
                    1 => &mut cfg.artifact_root,
                    2 => &mut cfg.event_root,
                    3 => &mut cfg.web_auth_root,
                    4 => &mut cfg.git_executable,
                    _ => &mut cfg.voice_helper_path,
                };
                *target = Some(invalid.into());
                assert!(matches!(
                    resolve_runtime_paths("/home/user", Some(&cfg)),
                    Err(ConfigPathError::InvalidAbsolutePath { .. })
                ));
            }
        }
        let cfg = ConfigFile {
            default_container: DefaultContainerConfig {
                runtime: Some("rkt".into()),
                ..Default::default()
            },
            ..Default::default()
        };
        assert!(matches!(
            resolve_runtime_paths("/home/user", Some(&cfg)),
            Err(ConfigPathError::InvalidDefaultContainer(_))
        ));
    }

    #[test]
    fn config_paths_catalog_url_rejects_remote_http_and_host_confusion() {
        for value in [
            "http://example.com",
            "http://localhost.evil",
            "http://localhost@evil",
            "https://",
            "https://bad host",
            "https://%",
            "https://example.com:65536",
            "https://example..com",
            "https://[::1",
            "https://999.0.0.1",
        ] {
            let cfg = ConfigFile {
                plugin_catalog_url: Some(value.into()),
                ..Default::default()
            };
            assert!(
                matches!(
                    resolve_runtime_paths("/home/user", Some(&cfg)),
                    Err(ConfigPathError::InvalidUrl { .. })
                ),
                "{value}"
            );
        }
        for value in [
            "https://example.com/catalog",
            "https://[2001:db8::1]/",
            "http://localhost:8080/catalog",
            "http://127.0.0.1/catalog",
            "http://[::1]:8080/",
        ] {
            let cfg = ConfigFile {
                plugin_catalog_url: Some(value.into()),
                ..Default::default()
            };
            assert!(
                resolve_runtime_paths("/home/user", Some(&cfg)).is_ok(),
                "{value}"
            );
        }
    }
}
