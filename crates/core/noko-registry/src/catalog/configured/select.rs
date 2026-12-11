//! Selection among the catalog entries that carry one workflow ID.
use super::super::{WorkflowCandidate, WorkflowQuery, WorkflowScope, resolve_workflow};
use super::{Catalog, CatalogEntry, CatalogError, CatalogScope, CatalogSession, CatalogSource};

impl Catalog {
    pub(crate) fn resolve_id_locked(
        &self,
        session: Option<&CatalogSession<'_>>,
        workflow_id: &str,
        origin_id: Option<&str>,
    ) -> Result<CatalogEntry, CatalogError> {
        select_by_id(
            self.entries_by_id(session, workflow_id, origin_id, None)?,
            workflow_id,
            origin_id,
            false,
        )
    }

    /// The inventory entries for a workflow ID, optionally within one scope.
    pub(super) fn entries_by_id(
        &self,
        session: Option<&CatalogSession<'_>>,
        workflow_id: &str,
        origin_id: Option<&str>,
        scope: Option<CatalogScope>,
    ) -> Result<Vec<CatalogEntry>, CatalogError> {
        Ok(self
            .compact_list_locked(session)?
            .into_iter()
            .filter(|entry| {
                entry.workflow_id == workflow_id
                    && (origin_id.is_none() || entry.origin_known)
                    && scope.is_none_or(|scope| entry.scope == scope)
            })
            .collect())
    }
}

/// Select one of the entries sharing a workflow ID.
///
/// `by_package_name` is Riela's rule for a derived workflow's parent: among
/// installed packages of equal rank the first by package name wins.
pub(super) fn select_by_id(
    mut entries: Vec<CatalogEntry>,
    workflow_id: &str,
    origin_id: Option<&str>,
    by_package_name: bool,
) -> Result<CatalogEntry, CatalogError> {
    // An unknown origin at the best rank makes that rank ambiguous. Surface
    // the unavailable entry before comparing any origin IDs. Deactivation
    // does not lower the best rank.
    let best = entries.iter().map(|entry| entry.candidate.rank).min();
    if origin_id.is_none()
        && let Some(unknown) = entries
            .iter()
            .find(|entry| Some(entry.candidate.rank) == best && !entry.origin_known)
    {
        return Ok(unknown.clone());
    }
    if by_package_name {
        let package =
            |entry: &CatalogEntry| entry.source == CatalogSource::Package && entry.candidate.active;
        let first = entries
            .iter()
            .filter(|entry| package(entry))
            .map(|entry| &entry.candidate)
            .min_by(|a, b| {
                (a.rank, &a.workflow_name, &a.origin_id).cmp(&(
                    b.rank,
                    &b.workflow_name,
                    &b.origin_id,
                ))
            })
            .map(|candidate| candidate.origin_id.clone());
        entries
            .retain(|entry| !package(entry) || first.as_ref() == Some(&entry.candidate.origin_id));
    }
    // Use the same precedence and integrity checks as the name-based resolver.
    let candidates: Vec<_> = entries
        .iter()
        .map(|entry| WorkflowCandidate {
            workflow_name: workflow_id.to_owned(),
            ..entry.candidate.clone()
        })
        .collect();
    let query = WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: workflow_id.to_owned(),
        origin_id: origin_id.map(str::to_owned),
        include_deactivated: false,
    };
    let winner = resolve_workflow(&query, &candidates).map_err(CatalogError::Resolve)?;
    entries
        .into_iter()
        .find(|entry| entry.candidate.origin_id == winner.origin_id)
        .ok_or(CatalogError::InvalidSource)
}
