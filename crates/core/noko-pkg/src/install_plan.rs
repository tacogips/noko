//! Read-only package operation planning. Materialization and commit are separate.
use std::collections::{BTreeMap, BTreeSet};

use crate::{
    integrity::PackageInspection,
    lockfile::{LOCK_LIMIT, LockEntry, LockFile, LockPlugin, LockSource},
    manifest::{Dependency, INTEGRITY_FORMAT, ManifestIntegrity, PackageKind, valid_package_name},
};

/// A dependency requirement derived from a decoded package manifest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Requirement {
    pub package_id: String,
    pub registry: Option<String>,
    pub branch: Option<String>,
    pub kind: Option<PackageKind>,
}

/// Independently acquired provenance and the result of a descriptor-pinned inspection.
pub struct Candidate<'a> {
    pub inspection: &'a PackageInspection,
    pub source: LockSource,
    /// Registry identity independently established during acquisition.
    pub registry: Option<String>,
    /// Branch independently established by acquisition, if any.
    pub branch: Option<String>,
    /// Trusted externally supplied framed digest, never taken from package metadata.
    pub expected_digest: &'a str,
}

#[derive(Debug, thiserror::Error)]
pub enum PlanError {
    #[error("invalid package: {0}")]
    Invalid(String),
    #[error("missing dependency {dependency} required by {package}")]
    Missing { package: String, dependency: String },
    #[error("package dependency cycle detected: {}", .0.join(" -> "))]
    Cycle(Vec<String>),
    #[error("conflicting package source or kind: {0}")]
    Conflict(String),
    #[error("cannot remove {package}: retained package {dependent} depends on it")]
    Required { package: String, dependent: String },
    #[error("package ci lock mismatch for {0}")]
    LockMismatch(String),
    #[error("package lockfile exceeds the {LOCK_LIMIT}-byte limit")]
    LockTooLarge,
}

/// A package tree operation keyed by manifest package identity.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Change {
    Upsert(String),
    Remove(String),
}

/// Complete in-memory proposal; `lock_bytes` are ready for the durable engine.
#[derive(Debug, Clone)]
pub struct InstallPlan {
    pub lock: LockFile,
    pub lock_bytes: Vec<u8>,
    pub dependencies: BTreeMap<String, Vec<String>>,
    pub order: Vec<String>,
    pub changes: Vec<Change>,
    /// Manifest registries of installed dependencies the plan was checked
    /// against, keyed by package identity. Empty unless an upsert needed them.
    pub retained_registries: BTreeMap<String, String>,
}

fn require_lock_size(bytes: &[u8]) -> Result<(), PlanError> {
    if bytes.len() as u64 > LOCK_LIMIT {
        return Err(PlanError::LockTooLarge);
    }
    Ok(())
}

fn planned_lock_bytes(lock: &LockFile) -> Result<Vec<u8>, PlanError> {
    let bytes = lock
        .canonical_bytes()
        .map_err(|error| PlanError::Invalid(error.to_string()))?;
    require_lock_size(&bytes)?;
    Ok(bytes)
}

/// Obtain requirements for iterative source acquisition, without touching paths.
pub fn requirements(inspection: &PackageInspection) -> Result<Vec<Requirement>, PlanError> {
    let mut result = BTreeMap::new();
    if let Some((_, workflow)) = &inspection.manifests().workflow {
        for dependency in workflow.dependencies.iter().flatten() {
            let requirement = match dependency {
                Dependency::Name(id) => Requirement {
                    package_id: id.clone(),
                    registry: None,
                    branch: None,
                    kind: None,
                },
                Dependency::Details(details) => Requirement {
                    package_id: details.package_id.clone(),
                    registry: details.registry.clone(),
                    branch: details.branch.clone(),
                    kind: details.kind,
                },
            };
            if !valid_package_name(&requirement.package_id) {
                return Err(PlanError::Invalid(requirement.package_id));
            }
            if result
                .insert(requirement.package_id.clone(), requirement.clone())
                .is_some()
            {
                return Err(PlanError::Conflict(requirement.package_id));
            }
        }
    }
    Ok(result.into_values().collect())
}

fn entry(candidate: &Candidate<'_>) -> Result<(LockEntry, Vec<Requirement>), PlanError> {
    let manifests = candidate.inspection.manifests();
    let (name, version, kind, registry, checksum, checksum_algorithm, plugins) =
        if let Some((_, workflow)) = &manifests.workflow {
            workflow
                .require_execution_supported()
                .map_err(|e| PlanError::Invalid(e.to_string()))?;
            let plugins = workflow
                .plugins
                .iter()
                .flatten()
                .map(|plugin| LockPlugin {
                    name: plugin.name.clone(),
                    version: plugin.version.clone(),
                    source_path: Some(plugin.source_path.clone()),
                    execution_kind: plugin.execution.as_ref().map(|e| match e.kind {
                        crate::manifest::ExecutionKind::NativeBundle => "nativeBundle".to_owned(),
                        crate::manifest::ExecutionKind::Declarative => "declarative".to_owned(),
                        crate::manifest::ExecutionKind::Container => "container".to_owned(),
                        crate::manifest::ExecutionKind::LocalCommand => "localCommand".to_owned(),
                    }),
                    content_digest: plugin.content_digest.clone(),
                })
                .collect();
            (
                workflow.name.clone(),
                workflow.version.clone(),
                workflow.kind,
                workflow.registry.clone(),
                workflow.checksum.clone(),
                workflow.checksum_algorithm.clone(),
                plugins,
            )
        } else if let Some(plugin) = &manifests.plugin {
            (
                plugin.id.clone(),
                Some(plugin.version.clone()),
                PackageKind::Plugin,
                None,
                None,
                None,
                Vec::new(),
            )
        } else {
            return Err(PlanError::Invalid("missing manifest".into()));
        };
    if !valid_package_name(&name) || version.as_deref().is_none_or(str::is_empty) {
        return Err(PlanError::Invalid(name));
    }
    if candidate.inspection.digest() != candidate.expected_digest
        || candidate.inspection.declared_checksum_matches() == Some(false)
        || !candidate.inspection.action_payloads_covered()
    {
        return Err(PlanError::LockMismatch(name));
    }
    let requirements = requirements(candidate.inspection)?;
    let mut plugins: Vec<LockPlugin> = plugins;
    plugins.sort();
    let source = candidate.source.clone();
    if !matches!(
        source.kind.as_str(),
        "Archive" | "Source" | "Registry" | "Installed" | "GitHub"
    ) {
        return Err(PlanError::Invalid(format!(
            "unsupported lock source kind: {}",
            source.kind
        )));
    }
    let lock = LockEntry {
        name,
        version,
        kind,
        registry: candidate.registry.clone().or(registry),
        branch: candidate.branch.clone(),
        integrity: Some(ManifestIntegrity {
            algorithm: "sha256".into(),
            format: Some(INTEGRITY_FORMAT.into()),
            digest: candidate.inspection.digest().into(),
            signatures: None,
        }),
        checksum,
        checksum_algorithm,
        source,
        dependencies: requirements.iter().map(|r| r.package_id.clone()).collect(),
        plugins,
    };
    lock.trusted_digest()
        .map_err(|e| PlanError::Invalid(e.to_string()))?;
    Ok((lock, requirements))
}

type DependencyGraph = BTreeMap<String, Vec<String>>;

fn topology(lock: &LockFile) -> Result<(DependencyGraph, Vec<String>), PlanError> {
    let mut graph = BTreeMap::new();
    for (id, entry) in &lock.packages {
        if id != &entry.name || !valid_package_name(id) {
            return Err(PlanError::Invalid(id.clone()));
        }
        let mut deps = entry.dependencies.clone();
        deps.sort();
        if deps.windows(2).any(|pair| pair[0] == pair[1]) {
            return Err(PlanError::Conflict(id.clone()));
        }
        for dep in &deps {
            if !lock.packages.contains_key(dep) {
                return Err(PlanError::Missing {
                    package: id.clone(),
                    dependency: dep.clone(),
                });
            }
        }
        graph.insert(id.clone(), deps);
    }
    fn visit(
        id: &str,
        graph: &BTreeMap<String, Vec<String>>,
        active: &mut Vec<String>,
        done: &mut BTreeSet<String>,
        order: &mut Vec<String>,
    ) -> Result<(), PlanError> {
        if done.contains(id) {
            return Ok(());
        }
        if let Some(pos) = active.iter().position(|item| item == id) {
            let mut cycle = active[pos..].to_vec();
            cycle.push(id.into());
            return Err(PlanError::Cycle(cycle));
        }
        active.push(id.into());
        for dep in &graph[id] {
            visit(dep, graph, active, done, order)?;
        }
        active.pop();
        done.insert(id.into());
        order.push(id.into());
        Ok(())
    }
    let mut done = BTreeSet::new();
    let mut order = Vec::new();
    for id in graph.keys() {
        visit(id, &graph, &mut Vec::new(), &mut done, &mut order)?;
    }
    Ok((graph, order))
}

/// Plan install or update; candidates must already have independently verified provenance.
pub fn plan_upsert(
    existing: &LockFile,
    candidates: &[Candidate<'_>],
) -> Result<InstallPlan, PlanError> {
    plan_upsert_retaining(existing, candidates, &BTreeMap::new())
}

fn manifest_registry(inspection: &PackageInspection) -> Option<&str> {
    let (_, workflow) = inspection.manifests().workflow.as_ref()?;
    workflow.registry.as_deref()
}

/// [`plan_upsert`] with the manifest registries of installed dependencies that
/// are not candidates. The caller must have verified each against its lock pin.
///
/// A required registry names either the identity recorded in the lock or, as in
/// Riela, the registry declared by the dependency's own manifest. A required
/// branch binds only a dependency acquired by this plan: as in Riela, an
/// installed dependency satisfies any pin and callers may report a difference.
pub(crate) fn plan_upsert_retaining(
    existing: &LockFile,
    candidates: &[Candidate<'_>],
    retained_registries: &BTreeMap<String, String>,
) -> Result<InstallPlan, PlanError> {
    let mut lock = existing.clone();
    let mut incoming = BTreeMap::new();
    let mut declared = BTreeMap::new();
    for candidate in candidates {
        let (entry, requirements) = entry(candidate)?;
        let name = entry.name.clone();
        declared.insert(name.clone(), manifest_registry(candidate.inspection));
        if incoming
            .insert(name.clone(), (entry, requirements))
            .is_some()
        {
            return Err(PlanError::Conflict(name));
        }
    }
    for (id, (entry, _)) in &incoming {
        lock.packages.insert(id.clone(), entry.clone());
    }
    for (id, (_, requirements)) in &incoming {
        for req in requirements {
            let dep = lock
                .packages
                .get(&req.package_id)
                .ok_or_else(|| PlanError::Missing {
                    package: id.clone(),
                    dependency: req.package_id.clone(),
                })?;
            let manifest = match declared.get(&req.package_id) {
                Some(registry) => *registry,
                None => retained_registries.get(&req.package_id).map(String::as_str),
            };
            let acquired = incoming.contains_key(&req.package_id);
            if req.kind.is_some_and(|kind| kind != dep.kind)
                || req.registry.as_deref().is_some_and(|registry| {
                    dep.registry.as_deref() != Some(registry) && manifest != Some(registry)
                })
                || (acquired && req.branch.is_some() && req.branch != dep.branch)
            {
                return Err(PlanError::Conflict(req.package_id.clone()));
            }
        }
    }
    let (dependencies, order) = topology(&lock)?;
    let changes = order
        .iter()
        .filter(|id| incoming.contains_key(*id))
        .cloned()
        .map(Change::Upsert)
        .collect();
    let lock_bytes = planned_lock_bytes(&lock)?;
    Ok(InstallPlan {
        lock,
        lock_bytes,
        dependencies,
        order,
        changes,
        retained_registries: retained_registries.clone(),
    })
}

/// Plan removal without orphaning any retained package.
pub fn plan_remove(existing: &LockFile, package: &str) -> Result<InstallPlan, PlanError> {
    if !existing.packages.contains_key(package) {
        return Err(PlanError::Invalid(package.into()));
    }
    for (id, entry) in &existing.packages {
        if id != package
            && entry
                .dependencies
                .iter()
                .any(|dependency| dependency == package)
        {
            return Err(PlanError::Required {
                package: package.into(),
                dependent: id.clone(),
            });
        }
    }
    let mut lock = existing.clone();
    lock.packages.remove(package);
    let (dependencies, order) = topology(&lock)?;
    let lock_bytes = planned_lock_bytes(&lock)?;
    Ok(InstallPlan {
        lock,
        lock_bytes,
        dependencies,
        order,
        changes: vec![Change::Remove(package.into())],
        retained_registries: BTreeMap::new(),
    })
}

/// Return replay acquisition requests in package identity order from the trusted lock.
pub fn replay_requests(trusted_bytes: &[u8]) -> Result<Vec<LockEntry>, PlanError> {
    let lock = LockFile::decode(trusted_bytes).map_err(|e| PlanError::Invalid(e.to_string()))?;
    topology(&lock)?;
    for entry in lock.packages.values() {
        entry
            .trusted_digest()
            .map_err(|_| PlanError::LockMismatch(entry.name.clone()))?;
    }
    Ok(lock.packages.into_values().collect())
}

/// Plan exact locked replay using only independently trusted lock entries as expectations.
pub fn plan_ci(
    trusted_bytes: &[u8],
    candidates: &[Candidate<'_>],
) -> Result<InstallPlan, PlanError> {
    plan_ci_selection(trusted_bytes, candidates, None)
}

/// Replay one lock entry while retaining the entire trusted lock byte-for-byte.
pub fn plan_ci_selected(
    trusted_bytes: &[u8],
    candidates: &[Candidate<'_>],
    name: &str,
) -> Result<InstallPlan, PlanError> {
    plan_ci_selection(trusted_bytes, candidates, Some(&[name.to_owned()]))
}

/// Replay a specified set of lock entries in a single transaction.
pub fn plan_ci_selected_set(
    trusted_bytes: &[u8],
    candidates: &[Candidate<'_>],
    names: &[String],
) -> Result<InstallPlan, PlanError> {
    plan_ci_selection(trusted_bytes, candidates, Some(names))
}

fn plan_ci_selection(
    trusted_bytes: &[u8],
    candidates: &[Candidate<'_>],
    selected: Option<&[String]>,
) -> Result<InstallPlan, PlanError> {
    require_lock_size(trusted_bytes)?;
    let lock = LockFile::decode(trusted_bytes).map_err(|e| PlanError::Invalid(e.to_string()))?;
    if selected.is_some_and(|names| names.iter().any(|name| !lock.packages.contains_key(name))) {
        return Err(PlanError::Invalid("unknown selected package".into()));
    }
    let mut seen = BTreeSet::new();
    for candidate in candidates {
        // Derive the id from typed inspection before looking up the trusted pin.
        let manifests = candidate.inspection.manifests();
        let name = manifests
            .workflow
            .as_ref()
            .map(|(_, w)| w.name.as_str())
            .or_else(|| manifests.plugin.as_ref().map(|p| p.id.as_str()))
            .ok_or_else(|| PlanError::Invalid("missing manifest".into()))?;
        let trusted = lock
            .packages
            .get(name)
            .ok_or_else(|| PlanError::LockMismatch(name.into()))?;
        let digest = trusted
            .trusted_digest()
            .map_err(|_| PlanError::LockMismatch(name.into()))?;
        let checked = Candidate {
            inspection: candidate.inspection,
            source: candidate.source.clone(),
            registry: candidate.registry.clone(),
            branch: candidate.branch.clone(),
            expected_digest: digest,
        };
        let (actual, _) = entry(&checked)?;
        let mut expected_dependencies = trusted.dependencies.clone();
        expected_dependencies.sort();
        if !seen.insert(name.to_owned())
            || actual.name != trusted.name
            || actual.version != trusted.version
            || actual.kind != trusted.kind
            || actual.registry != trusted.registry
            || actual.source != trusted.source
            || actual.dependencies != expected_dependencies
        {
            return Err(PlanError::LockMismatch(name.into()));
        }
    }
    if let Some(names) = selected {
        if seen.len() != names.len() || names.iter().any(|name| !seen.contains(name)) {
            return Err(PlanError::Invalid("locked candidate set incomplete".into()));
        }
    } else if seen.len() != lock.packages.len() {
        return Err(PlanError::Invalid("locked candidate set incomplete".into()));
    }
    let (dependencies, order) = topology(&lock)?;
    let changes = order
        .iter()
        .filter(|name| selected.is_none_or(|names| names.contains(name)))
        .cloned()
        .map(Change::Upsert)
        .collect();
    Ok(InstallPlan {
        lock,
        lock_bytes: trusted_bytes.to_vec(),
        dependencies,
        order,
        changes,
        retained_registries: BTreeMap::new(),
    })
}
