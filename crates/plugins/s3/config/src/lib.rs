#![forbid(unsafe_code)]
use noko_plugin_s3_core::{
    AddressingStyle, BucketName, DurabilityMode, LayoutPolicy, Operation, PrincipalId,
};
use serde::{Deserialize, Serialize};
use std::{
    net::SocketAddr,
    path::{Path, PathBuf},
};

#[derive(Debug, thiserror::Error)]
pub enum ConfigError {
    #[error("configuration file is inaccessible or insecure")]
    File,
    #[error("invalid configuration")]
    Invalid,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct S3Config {
    pub listener: ListenerConfig,
    pub limits: Limits,
    pub addressing_styles: Vec<AddressingStyle>,
    #[serde(default)]
    pub virtual_host_suffixes: Vec<String>,
    #[serde(default = "default_regions", rename = "acceptedSigV4Regions")]
    pub accepted_sigv4_regions: Vec<String>,
    #[serde(default)]
    pub health: HealthConfig,
    #[serde(default)]
    pub telemetry: TelemetryConfig,
    #[serde(default)]
    pub credentials: CredentialsConfig,
    #[serde(default)]
    pub authorization: AuthorizationConfig,
    pub backend: BackendConfig,
}
/// Controls the optional liveness and readiness endpoints.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HealthConfig {
    #[serde(default)]
    pub enabled: bool,
}
/// Controls the privacy-preserving JSONL telemetry sink.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TelemetryConfig {
    #[serde(default)]
    pub enabled: bool,
}
/// Paths to owner-controlled credential files; secrets are never inline.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CredentialsConfig {
    pub inbound_file: Option<PathBuf>,
    pub upstream_file: Option<PathBuf>,
    pub pagination_file: Option<PathBuf>,
}
/// Explicit grants; an empty list denies every operation.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AuthorizationConfig {
    #[serde(default)]
    pub grants: Vec<AuthorizationGrant>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AuthorizationGrant {
    pub principal: String,
    pub operation: Operation,
    pub bucket: String,
    pub key_prefix: Option<String>,
}
fn default_regions() -> Vec<String> {
    vec!["us-east-1".into()]
}
fn default_recovery() -> usize {
    10_000
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ListenerConfig {
    pub bind_addr: SocketAddr,
    pub tls_cert_path: Option<PathBuf>,
    pub tls_key_path: Option<PathBuf>,
    #[serde(default)]
    pub development_plaintext: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Limits {
    pub max_header_bytes: usize,
    pub max_object_bytes: u64,
    pub max_chunk_bytes: usize,
    pub max_in_flight_bytes: u64,
    pub max_concurrent_requests: usize,
    pub max_xml_bytes: usize,
    #[serde(default = "default_recovery")]
    pub max_recovery_commits: usize,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum BackendConfig {
    Posix(PosixBackendConfig),
    S3(UpstreamBackendConfig),
    Samba(SmbBackendConfig),
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PosixBackendConfig {
    pub root_dir: PathBuf,
    pub layout_policy: LayoutPolicy,
    pub durability_mode: DurabilityMode,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct UpstreamBackendConfig {
    pub endpoint: String,
    pub region: String,
    pub ca_cert_path: Option<PathBuf>,
    pub staging_dir: PathBuf,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SmbBackendConfig {
    pub server: String,
    pub share: String,
    pub domain: Option<String>,
    pub root_prefix: String,
}
impl S3Config {
    pub fn validate(&self) -> Result<(), ConfigError> {
        if self.listener.development_plaintext {
            if !self.listener.bind_addr.ip().is_loopback() {
                return Err(ConfigError::Invalid);
            }
        } else if self.listener.tls_cert_path.is_none() || self.listener.tls_key_path.is_none() {
            return Err(ConfigError::Invalid);
        }
        let l = &self.limits;
        if l.max_header_bytes == 0
            || l.max_object_bytes == 0
            || l.max_chunk_bytes == 0
            || l.max_in_flight_bytes == 0
            || l.max_concurrent_requests == 0
            || l.max_xml_bytes == 0
            || l.max_recovery_commits == 0
            || l.max_chunk_bytes as u64 > l.max_object_bytes
            || self.addressing_styles.is_empty()
            || self.accepted_sigv4_regions.is_empty()
            || self.accepted_sigv4_regions.iter().any(String::is_empty)
        {
            return Err(ConfigError::Invalid);
        }
        let paths = [
            self.credentials.inbound_file.as_deref(),
            self.credentials.upstream_file.as_deref(),
            self.credentials.pagination_file.as_deref(),
            self.listener.tls_cert_path.as_deref(),
            self.listener.tls_key_path.as_deref(),
        ];
        if paths
            .into_iter()
            .flatten()
            .any(|path| path.as_os_str().is_empty())
        {
            return Err(ConfigError::Invalid);
        }
        let grants = &self.authorization.grants;
        if grants.len() > 100_000
            || grants
                .iter()
                .map(|grant| &grant.principal)
                .collect::<std::collections::HashSet<_>>()
                .len()
                > 10_000
            || grants.iter().any(|grant| {
                PrincipalId::parse(&grant.principal).is_err()
                    || BucketName::parse(&grant.bucket).is_err()
                    || grant
                        .key_prefix
                        .as_ref()
                        .is_some_and(|prefix| prefix.contains('\0'))
            })
        {
            return Err(ConfigError::Invalid);
        }
        match &self.backend {
            BackendConfig::Posix(config) if config.root_dir.as_os_str().is_empty() => {
                return Err(ConfigError::Invalid);
            }
            BackendConfig::S3(config) => {
                let endpoint =
                    url::Url::parse(&config.endpoint).map_err(|_| ConfigError::Invalid)?;
                if !matches!(endpoint.scheme(), "http" | "https")
                    || endpoint.host().is_none()
                    || !endpoint.username().is_empty()
                    || endpoint.password().is_some()
                    || config.region.is_empty()
                    || config.staging_dir.as_os_str().is_empty()
                    || config
                        .ca_cert_path
                        .as_ref()
                        .is_some_and(|path| path.as_os_str().is_empty())
                {
                    return Err(ConfigError::Invalid);
                }
            }
            BackendConfig::Samba(config)
                if config.server.is_empty()
                    || config.share.is_empty()
                    || config.root_prefix.contains('\0') =>
            {
                return Err(ConfigError::Invalid);
            }
            _ => {}
        }
        Ok(())
    }
}
pub struct FsInspector;
impl FsInspector {
    /// Verify both directories resolve without symlinks and share a filesystem.
    pub fn require_same_filesystem(&self, first: &Path, second: &Path) -> Result<(), ConfigError> {
        let first = noko_fsafe::Root::open(first, true, None).map_err(|_| ConfigError::File)?;
        let second = noko_fsafe::Root::open(second, true, None).map_err(|_| ConfigError::File)?;
        if first.identity().dev != second.identity().dev {
            return Err(ConfigError::Invalid);
        }
        Ok(())
    }
    pub fn read_private(&self, path: &Path, limit: u64) -> Result<Vec<u8>, ConfigError> {
        noko_fsafe::read_private(
            path,
            limit,
            &noko_fsafe::OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
        )
        .map_err(|_| ConfigError::File)
    }
}
pub fn load_from_path(path: &Path) -> Result<S3Config, ConfigError> {
    let bytes = FsInspector.read_private(path, 1024 * 1024)?;
    let config: S3Config = serde_json::from_slice(&bytes).map_err(|_| ConfigError::Invalid)?;
    config.validate()?;
    Ok(config)
}
