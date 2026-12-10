//! Audit source extraction and Phase 8 filtering.
use crate::ParityError;
use std::{ffi::OsStr, path::Path};

/// Keep concrete CLI, runtime and plugin targets, daemon HTTP routes, and host
/// capabilities. Exclude Phase 8 desktop views and the webview asset handler.
/// Vemna documents specify the Go port rather than Phase 11 runtime parity;
/// their traceability is covered by Phase 10 C2.
pub fn extract(
    trees_path: &Path,
    vemna_root: Option<&Path>,
    path: &OsStr,
) -> Result<Vec<String>, ParityError> {
    let mut trees: noko_audit::PinnedTrees = serde_json::from_slice(&std::fs::read(trees_path)?)?;
    trees
        .resolve_tree_roots(vemna_root)
        .map_err(|e| ParityError::Invalid(e.to_string()))?;
    extract_from_trees(&trees, path)
}

pub(crate) fn extract_from_trees(
    trees: &noko_audit::PinnedTrees,
    path: &OsStr,
) -> Result<Vec<String>, ParityError> {
    let ids = noko_audit::extract_required_ids(trees, path)
        .map_err(|e| ParityError::Invalid(format!("audit extraction: {e}")))?;
    ids.into_iter().try_fold(Vec::new(), |mut kept, id| {
        if in_scope(&id)? {
            kept.push(id);
        }
        Ok(kept)
    })
}

fn in_scope(id: &str) -> Result<bool, ParityError> {
    // Upstream defect in noko-audit CLI action extraction: numeric backticked
    // flag defaults (for example 1000 and 120000) are emitted as cli IDs.
    // Real CLI names cannot be purely numeric; discard these false positives
    // until the source extractor distinguishes flag defaults from commands.
    if id
        .strip_prefix("cli:")
        .is_some_and(|name| !name.is_empty() && name.bytes().all(|byte| byte.is_ascii_digit()))
    {
        return Ok(false);
    }
    if id.starts_with("desktop:")
        || id == "hostweb:webview-asset-handler"
        || ["vemna-feature:", "vemna-plan:", "vemna-reference:"]
            .iter()
            .any(|prefix| id.starts_with(prefix))
    {
        return Ok(false);
    }
    if [
        "cli:",
        "binary:",
        "unit:",
        "subsystem:",
        "webapi:",
        "hostweb:",
    ]
    .iter()
    .any(|prefix| id.starts_with(prefix))
    {
        Ok(true)
    } else {
        Err(ParityError::Invalid(format!(
            "unknown audit ID namespace: {id}"
        )))
    }
}

#[cfg(test)]
mod tests {
    use super::in_scope;
    #[test]
    fn excludes_numeric_defaults_and_views_but_keeps_daemon_routes() {
        assert!(!in_scope("cli:1000").unwrap());
        assert!(!in_scope("cli:120000").unwrap());
        assert!(!in_scope("desktop:home").unwrap());
        assert!(!in_scope("hostweb:webview-asset-handler").unwrap());
        assert!(in_scope("cli:workflow run").unwrap());
        assert!(in_scope("webapi:GET /api/v1").unwrap());
        assert!(in_scope("hostweb:machine-apikey-graphql").unwrap());
        assert!(in_scope("unrecognized:feature").is_err());
    }
}

/// Extract stable IDs from every row of the required workflow/runtime audit.
pub fn runtime_ids(document: &str) -> Result<std::collections::BTreeSet<String>, ParityError> {
    let section = document
        .split("### 2.4 Complete Workflow Engine & Runtime Features Audit")
        .nth(1)
        .and_then(|s| s.split("### 2.5 ").next())
        .ok_or_else(|| ParityError::Invalid("missing runtime audit section".into()))?;
    let mut lines = section.lines();
    lines
        .find(|line| line.starts_with("| Workflow / Runtime Feature |"))
        .ok_or_else(|| ParityError::Invalid("missing runtime audit table".into()))?;
    let separator = lines
        .next()
        .ok_or_else(|| ParityError::Invalid("missing runtime audit separator".into()))?;
    if !separator.starts_with("|---") {
        return Err(ParityError::Invalid(
            "invalid runtime audit separator".into(),
        ));
    }
    let mut ids = std::collections::BTreeSet::new();
    for line in lines.take_while(|line| line.starts_with('|')) {
        let first = line.split('|').nth(1).unwrap_or_default();
        let slug = first
            .split(|c: char| !c.is_ascii_alphanumeric())
            .filter(|s| !s.is_empty())
            .map(str::to_ascii_lowercase)
            .collect::<Vec<_>>()
            .join("-");
        if slug.is_empty() || !ids.insert(format!("runtime:{slug}")) {
            return Err(ParityError::Invalid(
                "empty or duplicate runtime audit row".into(),
            ));
        }
    }
    if ids.is_empty() {
        return Err(ParityError::Invalid("empty runtime audit table".into()));
    }
    Ok(ids)
}

#[cfg(test)]
mod runtime_tests {
    use super::*;
    #[test]
    fn table_is_required_and_rows_are_unique() {
        assert!(runtime_ids("missing").is_err());
        let doc = "### 2.4 Complete Workflow Engine & Runtime Features Audit\n| Workflow / Runtime Feature | Other |\n|---|---|\n| Retry & backoff | a |\n\n### 2.5 Other";
        assert_eq!(
            runtime_ids(doc).unwrap(),
            std::collections::BTreeSet::from(["runtime:retry-backoff".into()])
        );
        assert!(
            runtime_ids(&doc.replace(
                "| Retry & backoff | a |",
                "| Retry & backoff | a |\n| Retry & backoff | b | "
            ))
            .is_err()
        );
        assert!(!in_scope("vemna-plan:p4-runtime").unwrap());
        assert!(!in_scope("vemna-feature:example").unwrap());
        assert!(!in_scope("vemna-reference:example").unwrap());
    }
}
