//! Local and cached package discovery, bounded HTTP refresh, and presentation.

use crate::{
    index::{INDEX_LIMIT, IndexPackage, local_packages, read_subset},
    registries::{
        INDEX_NAME, RegistryEntry, RegistryError, RegistryRoot, RegistryRootContent,
        RegistrySelection, candidate_roots, index_url_at, managed_cache_root, open_optional,
        read_registry_config, select_registries, stat_optional,
    },
};
use bytes::Bytes;
use http::{Request, header::ACCEPT};
use noko_dirtxn::pinfs::PinnedRoot;
use noko_fsafe::{FileKind, FsafeError};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, PublicIpGuard, read_body};
use std::{collections::BTreeSet, path::Path, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;
use url::Url;

const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

/// Create the ephemeral public-IP-only transport used for standard registry refresh.
pub fn registry_http_client() -> HttpxClient {
    HttpxClient::new(ClientOptions {
        timeout: Some(REQUEST_TIMEOUT),
        header_timeout: Some(REQUEST_TIMEOUT),
        ip_guard: Some(Arc::new(PublicIpGuard)),
        ..ClientOptions::default()
    })
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SearchFilter {
    pub query: Option<String>,
    pub tags: Vec<String>,
    pub backends: Vec<String>,
    pub limit: Option<usize>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct RegistryPackage {
    pub package: IndexPackage,
    pub registry_id: String,
    pub root: RegistryRoot,
    pub matched_fields: Vec<&'static str>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiscoveryCommand {
    Search,
    List,
    Status,
}

/// Registry discovery using caller-owned working directory, home, and HTTP transport.
pub struct RegistryDiscovery<'a> {
    working_directory: &'a Path,
    home: &'a Path,
    http: &'a dyn HttpDoer,
    raw_origin: Url,
}

impl<'a> RegistryDiscovery<'a> {
    pub fn new(working_directory: &'a Path, home: &'a Path, http: &'a dyn HttpDoer) -> Self {
        Self {
            working_directory,
            home,
            http,
            raw_origin: Url::parse("https://raw.githubusercontent.com/")
                .expect("valid default raw origin"),
        }
    }

    /// Override the transport endpoint from trusted application configuration.
    /// Registry config files cannot set this origin.
    pub fn with_raw_origin(mut self, origin: Url) -> Result<Self, RegistryError> {
        if !matches!(origin.scheme(), "http" | "https")
            || origin.host_str().is_none()
            || !origin.username().is_empty()
            || origin.password().is_some()
            || origin.query().is_some()
            || origin.fragment().is_some()
        {
            return Err(RegistryError::InvalidUrl);
        }
        self.raw_origin = origin;
        Ok(self)
    }

    /// Fetch all selected remote registries and store each validated body atomically.
    pub async fn refresh(
        &self,
        selection: &RegistrySelection,
        cancel: &CancellationToken,
    ) -> Result<(), RegistryError> {
        let selected = self.selected(selection)?;
        self.refresh_entries(&selected, cancel).await
    }

    /// Search or list the registry roots. Only search auto-refreshes when no root exists.
    pub async fn discover(
        &self,
        command: DiscoveryCommand,
        selection: &RegistrySelection,
        filter: &SearchFilter,
        refresh: bool,
        cancel: &CancellationToken,
    ) -> Result<Vec<RegistryPackage>, RegistryError> {
        let selected = self.selected(selection)?;
        if refresh {
            self.refresh_entries(&selected, cancel).await?;
        }
        let candidates = self.roots(&selected, selection.local_path.as_deref())?;
        let mut present = existing_roots(&candidates)?;
        if command == DiscoveryCommand::Search
            && present.is_empty()
            && selection.local_path.is_none()
            && !refresh
        {
            self.refresh_entries(&selected, cancel).await?;
            present = existing_roots(&candidates)?;
        }
        if command == DiscoveryCommand::Search && present.is_empty() {
            return Err(RegistryError::NoRoots(
                candidates.into_iter().map(|(_, root)| root.path).collect(),
            ));
        }
        let mut records = Vec::new();
        let mut seen = BTreeSet::new();
        for (registry, root, content) in present {
            for mut package in read_root_packages(&root, content)? {
                infer_workflow_id(&mut package);
                if seen.insert((
                    registry.clone(),
                    package.name.clone(),
                    package.directory.clone(),
                )) {
                    records.push(RegistryPackage {
                        package,
                        registry_id: registry.clone(),
                        root: root.clone(),
                        matched_fields: Vec::new(),
                    });
                }
            }
        }
        Ok(filter_packages(records, command, filter))
    }

    fn selected(&self, selection: &RegistrySelection) -> Result<Vec<RegistryEntry>, RegistryError> {
        select_registries(&read_registry_config(self.working_directory)?, selection)
    }

    fn roots(
        &self,
        entries: &[RegistryEntry],
        local_override: Option<&Path>,
    ) -> Result<Vec<(String, RegistryRoot)>, RegistryError> {
        let mut unique = BTreeSet::new();
        let mut result = Vec::new();
        for registry in entries {
            for root in
                candidate_roots(self.working_directory, self.home, registry, local_override)?
            {
                if unique.insert(root.path.clone()) {
                    result.push((registry.id.clone(), root));
                }
            }
        }
        Ok(result)
    }

    async fn refresh_entries(
        &self,
        entries: &[RegistryEntry],
        cancel: &CancellationToken,
    ) -> Result<(), RegistryError> {
        for entry in entries.iter().filter(|entry| !entry.url.is_empty()) {
            self.fetch(entry, cancel).await?;
        }
        Ok(())
    }

    async fn fetch(
        &self,
        entry: &RegistryEntry,
        cancel: &CancellationToken,
    ) -> Result<(), RegistryError> {
        let request = Request::get(index_url_at(entry, &self.raw_origin)?.as_str())
            .header(ACCEPT, "application/json")
            .body(Bytes::new())?;
        let transfer = async {
            let response = self.http.execute(request, cancel).await?;
            if !response.status().is_success() {
                return Err(RegistryError::HttpStatus(response.status()));
            }
            Ok::<_, RegistryError>(read_body(response, INDEX_LIMIT).await?)
        };
        let received = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(RegistryError::Interrupted),
            result = tokio::time::timeout(REQUEST_TIMEOUT, transfer) => {
                result.map_err(|_| RegistryError::Interrupted)??
            }
        };
        read_subset(&received)?;
        if cancel.is_cancelled() {
            return Err(RegistryError::Interrupted);
        }
        let cache_path = managed_cache_root(self.home, entry)?;
        let home = noko_fsafe::standardize_path(self.home)?;
        let relative = cache_path
            .strip_prefix(&home)
            .map_err(|_| FsafeError::InvalidPath)?;
        let cache = PinnedRoot::open_anchored(&home, relative, true, None)?;
        if let Some(stat) = stat_optional(cache.root(), INDEX_NAME)?
            && stat.info.kind != FileKind::Regular
        {
            return Err(RegistryError::InvalidEntry(
                cache_path.display().to_string(),
            ));
        }
        cache.require_configured_path_identity()?;
        cache.root().write_atomic(INDEX_NAME, &received, 0o600)?;
        cache.require_configured_path_identity()?;
        Ok(())
    }
}

fn existing_roots(
    candidates: &[(String, RegistryRoot)],
) -> Result<Vec<(String, RegistryRoot, RegistryRootContent)>, RegistryError> {
    let mut present = Vec::new();
    for (registry, root) in candidates {
        if let Some(kind) = root.availability()? {
            present.push((registry.clone(), root.clone(), kind));
        }
    }
    Ok(present)
}

fn read_root_packages(
    root: &RegistryRoot,
    content: RegistryRootContent,
) -> Result<Vec<IndexPackage>, RegistryError> {
    let pinned = open_optional(&root.path)?.ok_or(FsafeError::IdentityChanged)?;
    let directory = pinned.root();
    let index = stat_optional(directory, INDEX_NAME)?;
    let packages = if let Some(index) = index {
        if index.info.kind != FileKind::Regular {
            return Err(RegistryError::InvalidEntry(root.path.display().to_string()));
        }
        let bytes = directory.read_file(INDEX_NAME, INDEX_LIMIT)?;
        if stat_optional(directory, INDEX_NAME)? != Some(index) {
            return Err(FsafeError::IdentityChanged.into());
        }
        read_subset(&bytes)?.packages
    } else {
        if content == RegistryRootContent::Index {
            return Err(FsafeError::IdentityChanged.into());
        }
        local_packages(directory)?
    };
    pinned.require_configured_path_identity()?;
    Ok(packages)
}

fn infer_workflow_id(package: &mut IndexPackage) {
    if !package.workflow_ids.is_empty() {
        return;
    }
    if let Some(id) = package
        .workflow
        .as_ref()
        .and_then(|workflow| workflow.directory.as_deref())
        .and_then(|directory| Path::new(directory).file_name())
        .and_then(|id| id.to_str())
    {
        package.workflow_ids.push(id.to_owned());
    }
}

/// Match any requested tag and backend independently, then sort before applying the limit.
pub fn filter_packages(
    mut packages: Vec<RegistryPackage>,
    command: DiscoveryCommand,
    filter: &SearchFilter,
) -> Vec<RegistryPackage> {
    let requested_tags: BTreeSet<_> = filter.tags.iter().map(|tag| tag.to_lowercase()).collect();
    let requested_backends: BTreeSet<_> = filter
        .backends
        .iter()
        .map(|backend| backend.to_lowercase())
        .collect();
    let query = filter.query.as_deref().filter(|query| !query.is_empty());
    let search_query = query.map(str::to_lowercase);
    packages.retain_mut(|record| {
        let package = &record.package;
        let matches_any = |wanted: &BTreeSet<String>, available: &[String]| {
            wanted.is_empty()
                || available
                    .iter()
                    .any(|value| wanted.contains(&value.to_lowercase()))
        };
        if !matches_any(&requested_tags, &package.tags)
            || !matches_any(&requested_backends, &package.backends)
        {
            return false;
        }
        record.matched_fields.clear();
        match (command, query) {
            (_, None) => true,
            (DiscoveryCommand::Search, Some(_)) => {
                record.matched_fields =
                    matching_fields(package, search_query.as_deref().unwrap_or_default());
                !record.matched_fields.is_empty()
            }
            (_, Some(name)) => package.name == name,
        }
    });
    packages.sort_by(|a, b| {
        (&a.package.name, &a.package.directory).cmp(&(&b.package.name, &b.package.directory))
    });
    if let Some(limit) = filter.limit {
        packages.truncate(limit);
    }
    packages
}

fn matching_fields(package: &IndexPackage, query: &str) -> Vec<&'static str> {
    let contains = |value: &str| value.to_lowercase().contains(query);
    let matches = [
        ("name", contains(&package.name)),
        ("title", package.title.as_deref().is_some_and(contains)),
        (
            "description",
            package.description.as_deref().is_some_and(contains),
        ),
        ("tags", package.tags.iter().any(|tag| contains(tag))),
        (
            "backends",
            package.backends.iter().any(|backend| contains(backend)),
        ),
        (
            "workflowIds",
            package.workflow_ids.iter().any(|id| contains(id)),
        ),
        (
            "plugins",
            package.plugins.iter().any(|plugin| contains(&plugin.name)),
        ),
        (
            "pluginExecution",
            package
                .plugins
                .iter()
                .filter_map(|plugin| plugin.execution_kind())
                .any(contains),
        ),
        (
            "addons",
            package.addons.iter().any(|addon| contains(&addon.name)),
        ),
        (
            "addonExecution",
            package
                .addons
                .iter()
                .filter_map(|addon| addon.execution_kind())
                .any(contains),
        ),
    ];
    matches
        .into_iter()
        .filter_map(|(name, matched)| matched.then_some(name))
        .collect()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiscoveryOutput {
    Text,
    Table,
}

/// Render registry-only rows. Installed status joins are supplied by the locked package store.
pub fn render_packages(
    packages: &[RegistryPackage],
    command: DiscoveryCommand,
    output: DiscoveryOutput,
) -> String {
    let mut lines = Vec::new();
    if output == DiscoveryOutput::Table {
        lines.push(
            match command {
                DiscoveryCommand::Search => "PACKAGE\tWORKFLOW\tREGISTRY\tTAGS\tSUMMARY",
                DiscoveryCommand::List | DiscoveryCommand::Status => {
                    "PACKAGE\tVERSION\tKIND\tTAGS\tSTATUS"
                }
            }
            .to_owned(),
        );
    }
    for record in packages {
        let package = &record.package;
        let tags = package.tags.join(", ");
        let workflows = package.workflow_ids.join(", ");
        let summary = package.description.as_deref().or(package.title.as_deref());
        let cells = match command {
            DiscoveryCommand::Search => [
                &package.name,
                &workflows,
                &record.registry_id,
                &tags,
                summary.unwrap_or(""),
            ],
            DiscoveryCommand::List | DiscoveryCommand::Status => [
                &package.name,
                package.version.as_deref().unwrap_or(""),
                package.kind.as_str(),
                &tags,
                "available",
            ],
        };
        let row = cells.map(safe_cell);
        let delimiter = if output == DiscoveryOutput::Table {
            "\t"
        } else {
            "  "
        };
        lines.push(row.join(delimiter));
    }
    if !packages.is_empty() && output == DiscoveryOutput::Text {
        lines.push(
            match command {
                DiscoveryCommand::Search => "Next: noko workflow package",
                DiscoveryCommand::List | DiscoveryCommand::Status => "Next: noko package",
            }
            .to_owned(),
        );
    }
    lines.join("\n")
}

fn safe_cell(cell: &str) -> String {
    let clean: String = cell
        .chars()
        .map(|ch| if ch.is_control() { ' ' } else { ch })
        .collect();
    if clean.trim().is_empty() {
        "-".to_owned()
    } else {
        clean
    }
}

/// Locate the checked archive for the first matching root, respecting registry order.
pub fn find_archive(
    working_directory: &Path,
    home: &Path,
    registry: &RegistryEntry,
    local_override: Option<&Path>,
    name: &str,
) -> Result<Option<crate::index::ArchiveEntry>, RegistryError> {
    for root in candidate_roots(working_directory, home, registry, local_override)? {
        let Some(pinned) = open_optional(&root.path)? else {
            continue;
        };
        let Some(stat) = stat_optional(pinned.root(), INDEX_NAME)? else {
            continue;
        };
        if stat.info.kind != FileKind::Regular {
            return Err(RegistryError::InvalidEntry(root.path.display().to_string()));
        }
        let bytes = pinned.root().read_file(INDEX_NAME, INDEX_LIMIT)?;
        if stat_optional(pinned.root(), INDEX_NAME)? != Some(stat) {
            return Err(FsafeError::IdentityChanged.into());
        }
        pinned.require_configured_path_identity()?;
        if let Some(entry) = read_subset(&bytes)?.archive_entry(name)? {
            return Ok(Some(entry));
        }
    }
    Ok(None)
}
