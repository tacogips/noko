//! Configured package registries and ordered local index candidates.

use noko_dirtxn::pinfs::PinnedRoot;
use noko_fsafe::{FileKind, FsafeError, Root, StatInfo, standardize_path};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeSet,
    io,
    path::{Path, PathBuf},
};
use url::Url;

const CURRENT_CONFIG: &str = ".noko/workflow-packages/registries.json";
const LEGACY_CONFIG: &str = ".riela/workflow-packages/registries.json";
const CONFIG_LIMIT: u64 = 1024 * 1024;
pub(crate) const INDEX_NAME: &str = "registry-index.json";

/// Registry configuration or discovery failure.
#[derive(Debug, thiserror::Error)]
pub enum RegistryError {
    #[error("invalid package registry ID: {0}")]
    InvalidId(String),
    #[error("duplicate package registry ID: {0}")]
    DuplicateId(String),
    #[error("package registry not found: {0}")]
    NotFound(String),
    #[error("no package roots found; searched: {0:?}")]
    NoRoots(Vec<PathBuf>),
    #[error("registry URL must be https://github.com/<owner>/<repo>")]
    InvalidUrl,
    #[error("invalid registry default branch: {0}")]
    InvalidBranch(String),
    #[error("invalid registry filesystem entry: {0}")]
    InvalidEntry(String),
    #[error("registry index HTTP request failed with status {0}")]
    HttpStatus(http::StatusCode),
    #[error("registry index HTTP request was cancelled or timed out")]
    Interrupted,
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Request(#[from] http::Error),
    #[error(transparent)]
    Transport(#[from] noko_httpx::HttpxError),
    #[error(transparent)]
    Index(#[from] crate::index::IndexError),
}

/// A configured registry. A locally selected synthetic entry has an empty URL.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegistryEntry {
    pub id: String,
    pub url: String,
    #[serde(default = "main_branch")]
    pub default_branch: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_path: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub registered_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
}

fn main_branch() -> String {
    "main".to_owned()
}

/// Registries in their configured priority order.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RegistryConfig {
    pub registries: Vec<RegistryEntry>,
}

/// Caller-selected registry overrides.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RegistrySelection {
    pub registry_url: Option<String>,
    pub registry: Option<String>,
    pub local_path: Option<PathBuf>,
    pub branch: Option<String>,
}

pub(crate) fn missing(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == io::ErrorKind::NotFound)
}

pub(crate) fn stat_optional(root: &Root, relative: &str) -> Result<Option<StatInfo>, FsafeError> {
    match root.stat_at(relative) {
        Ok(stat) => Ok(Some(stat)),
        Err(error) if missing(&error) => Ok(None),
        Err(error) => Err(error),
    }
}

pub(crate) fn open_optional(path: &Path) -> Result<Option<PinnedRoot>, FsafeError> {
    match PinnedRoot::open_from_slash(path, false, None) {
        Ok(root) => Ok(Some(root)),
        Err(error) if missing(&error) => Ok(None),
        Err(error) => Err(error),
    }
}

pub(crate) fn valid_registry_id(id: &str) -> bool {
    valid_token(id, 80)
}

fn valid_token(value: &str, max: usize) -> bool {
    !value.is_empty()
        && value.len() <= max
        && value.as_bytes()[0].is_ascii_alphanumeric()
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"._-".contains(&byte))
}

pub(crate) fn github_repository(value: &str) -> Option<(&str, &str)> {
    let path = value
        .strip_prefix("https://github.com/")?
        .trim_end_matches('/');
    let (owner, repo) = path.split_once('/')?;
    let repo = repo.strip_suffix(".git").unwrap_or(repo);
    (valid_token(owner, 39) && valid_token(repo, 100)).then_some((owner, repo))
}

fn same_repository(left: &str, right: &str) -> bool {
    github_repository(left)
        .zip(github_repository(right))
        .is_some_and(|((lo, lr), (ro, rr))| {
            lo.eq_ignore_ascii_case(ro) && lr.eq_ignore_ascii_case(rr)
        })
}

fn valid_branch(branch: &str) -> bool {
    branch.len() <= 255 && branch.split('/').all(|segment| valid_token(segment, 120))
}

fn validate_config(config: &RegistryConfig) -> Result<(), RegistryError> {
    let mut ids = BTreeSet::new();
    for registry in &config.registries {
        if !valid_registry_id(&registry.id) {
            return Err(RegistryError::InvalidId(registry.id.clone()));
        }
        if !ids.insert(&registry.id) {
            return Err(RegistryError::DuplicateId(registry.id.clone()));
        }
        if github_repository(&registry.url).is_none() {
            return Err(RegistryError::InvalidUrl);
        }
        if !valid_branch(&registry.default_branch) {
            return Err(RegistryError::InvalidBranch(
                registry.default_branch.clone(),
            ));
        }
    }
    Ok(())
}

/// Read the current config, falling back to legacy only if the current file is absent.
pub fn read_registry_config(working_directory: &Path) -> Result<RegistryConfig, RegistryError> {
    let pinned = PinnedRoot::open_from_slash(working_directory, false, None)?;
    let root = pinned.root();
    for relative in [CURRENT_CONFIG, LEGACY_CONFIG] {
        let Some(stat) = stat_optional(root, relative)? else {
            continue;
        };
        if stat.info.kind != FileKind::Regular {
            return Err(RegistryError::InvalidEntry(relative.to_owned()));
        }
        let bytes = root.read_file(relative, CONFIG_LIMIT)?;
        if stat_optional(root, relative)? != Some(stat) {
            return Err(FsafeError::IdentityChanged.into());
        }
        let config = serde_json::from_slice(&bytes)?;
        validate_config(&config)?;
        pinned.require_configured_path_identity()?;
        return Ok(config);
    }
    Ok(RegistryConfig::default())
}

/// Resolve URL, registered ID, local-only, or all configured registries in that order.
pub fn select_registries(
    config: &RegistryConfig,
    selection: &RegistrySelection,
) -> Result<Vec<RegistryEntry>, RegistryError> {
    validate_config(config)?;
    if let Some(branch) = &selection.branch
        && !valid_branch(branch)
    {
        return Err(RegistryError::InvalidBranch(branch.clone()));
    }
    let selector = selection.registry.as_deref();
    let explicit = selection
        .registry_url
        .as_deref()
        .or_else(|| selector.filter(|candidate| github_repository(candidate).is_some()));
    let mut selected = if let Some(url) = explicit {
        let (owner, repo) = github_repository(url).ok_or(RegistryError::InvalidUrl)?;
        let registered = config
            .registries
            .iter()
            .find(|entry| same_repository(&entry.url, url))
            .or_else(|| {
                config
                    .registries
                    .iter()
                    .find(|entry| Some(entry.id.as_str()) == selector)
            });
        let mut entry = registered.cloned().unwrap_or_else(|| RegistryEntry {
            id: format!("github-{owner}-{repo}"),
            url: String::new(),
            default_branch: main_branch(),
            local_path: None,
            registered_at: None,
            updated_at: None,
        });
        entry.url = url.to_owned();
        vec![entry]
    } else if let Some(id) = selector {
        vec![
            config
                .registries
                .iter()
                .find(|entry| entry.id == id)
                .cloned()
                .ok_or_else(|| RegistryError::NotFound(id.to_owned()))?,
        ]
    } else if selection.local_path.is_some() {
        vec![RegistryEntry {
            id: "local".to_owned(),
            url: String::new(),
            default_branch: main_branch(),
            local_path: None,
            registered_at: None,
            updated_at: None,
        }]
    } else {
        config.registries.clone()
    };
    for entry in &mut selected {
        if let Some(branch) = &selection.branch {
            entry.default_branch.clone_from(branch);
        }
        if let Some(local) = &selection.local_path {
            entry.local_path = Some(local.clone());
        }
    }
    Ok(selected)
}

/// How a registry candidate was located.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RegistryRootSource {
    Flag,
    Configured,
    Sibling,
    Managed,
}

/// Registry checkout or cache root containing packages/ and/or registry-index.json.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RegistryRoot {
    pub path: PathBuf,
    pub source: RegistryRootSource,
}

impl RegistryRoot {
    /// Existing index wins over directory scanning. An invalid present entry fails closed.
    pub fn availability(&self) -> Result<Option<RegistryRootContent>, RegistryError> {
        let Some(pinned) = open_optional(&self.path)? else {
            return Ok(None);
        };
        let root = pinned.root();
        for (relative, kind, content) in [
            (INDEX_NAME, FileKind::Regular, RegistryRootContent::Index),
            (
                "packages",
                FileKind::Directory,
                RegistryRootContent::Packages,
            ),
        ] {
            if let Some(stat) = stat_optional(root, relative)? {
                if stat.info.kind != kind {
                    return Err(RegistryError::InvalidEntry(format!(
                        "{}/{}",
                        self.path.display(),
                        relative
                    )));
                }
                pinned.require_configured_path_identity()?;
                return Ok(Some(content));
            }
        }
        Ok(None)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RegistryRootContent {
    Index,
    Packages,
}

/// Managed cache path for this registry's key.
pub fn managed_cache_root(home: &Path, registry: &RegistryEntry) -> Result<PathBuf, RegistryError> {
    if !valid_token(&registry.id, 220) {
        return Err(RegistryError::InvalidId(registry.id.clone()));
    }
    Ok(standardize_path(
        &home.join(".noko/registries").join(&registry.id),
    )?)
}

/// Build ordered logical roots, deduplicating equivalent lexical paths.
pub fn candidate_roots(
    working_directory: &Path,
    home: &Path,
    registry: &RegistryEntry,
    local_override: Option<&Path>,
) -> Result<Vec<RegistryRoot>, RegistryError> {
    let working_directory = standardize_path(working_directory)?;
    let configured = |local: &Path, source| -> Result<_, RegistryError> {
        if local.as_os_str().is_empty() {
            return Err(RegistryError::InvalidEntry(
                "empty registry local path".to_owned(),
            ));
        }
        Ok(RegistryRoot {
            path: standardize_path(&working_directory.join(local))?,
            source,
        })
    };
    if let Some(local) = local_override {
        return Ok(vec![configured(local, RegistryRootSource::Flag)?]);
    }
    let mut roots = Vec::with_capacity(3);
    if let Some(local) = &registry.local_path {
        roots.push(configured(local, RegistryRootSource::Configured)?);
    }
    let mut sibling = working_directory.into_os_string();
    sibling.push("-packages");
    roots.push(RegistryRoot {
        path: PathBuf::from(sibling),
        source: RegistryRootSource::Sibling,
    });
    roots.push(RegistryRoot {
        path: managed_cache_root(home, registry)?,
        source: RegistryRootSource::Managed,
    });
    let mut unique = BTreeSet::new();
    roots.retain(|root| unique.insert(root.path.clone()));
    Ok(roots)
}

/// Standard GitHub raw URL for fetching one configured registry index.
pub fn registry_index_url(registry: &RegistryEntry) -> Result<Url, RegistryError> {
    let endpoint =
        Url::parse("https://raw.githubusercontent.com/").expect("valid fixed raw origin");
    index_url_at(registry, &endpoint)
}

pub(crate) fn index_url_at(
    registry: &RegistryEntry,
    raw_origin: &Url,
) -> Result<Url, RegistryError> {
    let (owner, repo) = github_repository(&registry.url).ok_or(RegistryError::InvalidUrl)?;
    if !valid_branch(&registry.default_branch) {
        return Err(RegistryError::InvalidBranch(
            registry.default_branch.clone(),
        ));
    }
    let mut url = raw_origin.clone();
    url.path_segments_mut()
        .map_err(|_| RegistryError::InvalidUrl)?
        .pop_if_empty()
        .push(owner)
        .push(repo)
        .extend(registry.default_branch.split('/'))
        .push(INDEX_NAME);
    Ok(url)
}
