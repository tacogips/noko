//! Deterministic catalog selection.

mod configured;
pub(crate) use configured::witness::AdmittedSourceWitness;
pub use configured::{
    Catalog, CatalogEntry, CatalogError, CatalogPackage, CatalogScope, CatalogSource,
    DerivedParent, DirectSource, PackageReader, ParentPackages,
};

use crate::{IntegrityStatus, PluginActionBinding};

/// Workflow source precedence, in ascending priority order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum WorkflowRank {
    ProjectAuthored,
    UserAuthored,
    ProjectPackage,
    UserPackage,
    UserMutable,
    Direct,
}

/// Restriction on workflow source scope.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WorkflowScope {
    Project,
    User,
    Auto,
}

/// A catalog entry, including its verification result.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkflowCandidate {
    pub origin_id: String,
    pub workflow_name: String,
    pub rank: WorkflowRank,
    pub active: bool,
    pub integrity: IntegrityStatus,
}

/// Query parameters for workflow resolution.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkflowQuery {
    pub scope: WorkflowScope,
    pub name: String,
    pub origin_id: Option<String>,
    pub include_deactivated: bool,
}

/// Failure to select an eligible workflow or plugin.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResolveError {
    NotFound,
    InvalidOrigin,
    WorkflowDeactivated,
    DigestMismatch,
    PluginDisabled,
    ExcludedStandaloneOnly,
    AmbiguousBinding,
}

/// Select a workflow without falling through an invalid or deactivated winner.
///
/// The best matching rank is fixed before activation is considered, so a
/// deactivated source never exposes a lower-ranked shadow. Only peers of that
/// same rank remain eligible.
pub fn resolve_workflow<'a>(
    query: &WorkflowQuery,
    entries: &'a [WorkflowCandidate],
) -> Result<&'a WorkflowCandidate, ResolveError> {
    let allowed = |entry: &&WorkflowCandidate| match query.scope {
        WorkflowScope::Project => matches!(
            entry.rank,
            WorkflowRank::ProjectAuthored | WorkflowRank::ProjectPackage
        ),
        WorkflowScope::User => !matches!(
            entry.rank,
            WorkflowRank::ProjectAuthored | WorkflowRank::ProjectPackage
        ),
        WorkflowScope::Auto => true,
    };
    let matching: Vec<_> = entries
        .iter()
        .filter(|entry| entry.workflow_name == query.name)
        .filter(allowed)
        .filter(|entry| {
            query
                .origin_id
                .as_ref()
                .is_none_or(|id| id == &entry.origin_id)
        })
        .collect();
    let Some(best) = matching.iter().map(|entry| entry.rank).min() else {
        return Err(if query.origin_id.is_some() {
            ResolveError::InvalidOrigin
        } else {
            ResolveError::NotFound
        });
    };
    let winner = matching
        .into_iter()
        .filter(|entry| entry.rank == best && (query.include_deactivated || entry.active))
        .min_by(|a, b| a.origin_id.cmp(&b.origin_id))
        .ok_or(ResolveError::WorkflowDeactivated)?;
    if winner.integrity != IntegrityStatus::Verified {
        return Err(ResolveError::DigestMismatch);
    }
    Ok(winner)
}

/// Plugin source precedence.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum PluginScope {
    Project,
    User,
    EmbeddedOfficial,
}

/// A plugin and its declared action bindings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginEntry {
    pub id: String,
    pub scope: PluginScope,
    pub enabled: bool,
    pub integrity: IntegrityStatus,
    /// SHA-256 of the manifest supplying these bindings.
    pub manifest_digest: [u8; 32],
    pub actions: Vec<PluginActionBinding>,
}

/// A verified plugin action and its policy-limited host scopes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedPlugin<'a> {
    pub plugin_id: &'a str,
    pub action: &'a PluginActionBinding,
    /// SHA-256 of the verified winning manifest.
    pub manifest_digest: [u8; 32],
    pub effective_scopes: Vec<String>,
}

/// Resolve a plugin workflow ID using only manifest-provided executables.
pub fn resolve_plugin<'a>(
    workflow_id: &str,
    policy_ceiling: &[String],
    entries: &'a [PluginEntry],
) -> Result<ResolvedPlugin<'a>, ResolveError> {
    if workflow_id.starts_with("noko/apple-") || workflow_id.starts_with("riela/apple-") {
        return Err(ResolveError::ExcludedStandaloneOnly);
    }
    let bindings: Vec<_> = entries
        .iter()
        .flat_map(|entry| {
            entry
                .actions
                .iter()
                .filter(move |action| action.workflow_ids.iter().any(|id| id == workflow_id))
                .map(move |action| (entry, action))
        })
        .collect();
    let rank = bindings
        .iter()
        .map(|(entry, _)| entry.scope)
        .min()
        .ok_or(ResolveError::NotFound)?;
    let enabled: Vec<_> = bindings
        .into_iter()
        .filter(|(entry, _)| entry.scope == rank && entry.enabled)
        .collect();
    let (entry, action) = match enabled.as_slice() {
        [] => return Err(ResolveError::PluginDisabled),
        [binding] => *binding,
        _ => return Err(ResolveError::AmbiguousBinding),
    };
    if entry.integrity != IntegrityStatus::Verified {
        return Err(ResolveError::DigestMismatch);
    }
    Ok(ResolvedPlugin {
        plugin_id: &entry.id,
        action,
        manifest_digest: entry.manifest_digest,
        effective_scopes: action
            .host_scopes
            .iter()
            .filter(|scope| policy_ceiling.contains(scope))
            .cloned()
            .collect(),
    })
}
