//! Fail-closed loading of the audit TOML ledgers.
use std::{
    collections::HashSet,
    fs,
    path::{Component, Path},
};

use serde::Deserialize;

use crate::{
    io::{AuditError, Ledgers},
    wire,
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Index {
    schema: u32,
    include: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Rows {
    schema: u32,
    #[serde(default)]
    row: Vec<wire::TraceRow>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Defects {
    schema: u32,
    #[serde(default)]
    defect: Vec<wire::DefectRow>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Gaps {
    schema: u32,
    #[serde(default)]
    gap: Vec<wire::GapRow>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Drifts {
    schema: u32,
    #[serde(default)]
    drift: Vec<wire::DriftRow>,
}

fn parse<T: serde::de::DeserializeOwned>(path: &Path, key: &str) -> Result<T, AuditError> {
    let text = fs::read_to_string(path)
        .map_err(|error| AuditError(format!("{}: {key}: {error}", path.display())))?;
    toml::from_str(&text).map_err(|error| AuditError(format!("{}: {key}: {error}", path.display())))
}

fn schema(path: &Path, value: u32) -> Result<(), AuditError> {
    if value != 1 {
        return Err(AuditError(format!(
            "{}: schema: expected 1",
            path.display()
        )));
    }
    Ok(())
}

/// Load the ledger index and all referenced files in their declared order.
///
/// # Errors
/// Returns an error for missing, malformed, or unsafe ledger files.
pub fn load_ledgers(directory: &Path) -> Result<Ledgers, AuditError> {
    let index_path = directory.join("traceability.toml");
    let index: Index = parse(&index_path, "include")?;
    schema(&index_path, index.schema)?;
    if index.include.is_empty() {
        return Err(AuditError(format!(
            "{}: include: must not be empty",
            index_path.display()
        )));
    }
    let root = fs::canonicalize(directory)
        .map_err(|error| AuditError(format!("{}: include: {error}", index_path.display())))?;
    let mut seen = HashSet::new();
    let mut rows = Vec::new();
    for (position, include) in index.include.iter().enumerate() {
        let key = format!("include[{position}]");
        let relative = Path::new(include);
        if relative.as_os_str().is_empty()
            || relative
                .components()
                .any(|c| !matches!(c, Component::Normal(_)))
        {
            return Err(AuditError(format!(
                "{}: {key}: invalid relative path",
                index_path.display()
            )));
        }
        let path = directory.join(relative);
        let canonical = fs::canonicalize(&path).map_err(|error| {
            AuditError(format!(
                "{}: {key}: {}: {error}",
                index_path.display(),
                path.display()
            ))
        })?;
        if !canonical.starts_with(&root) {
            return Err(AuditError(format!(
                "{}: {key}: path escapes ledger directory",
                index_path.display()
            )));
        }
        if !seen.insert(canonical.clone()) {
            return Err(AuditError(format!(
                "{}: {key}: duplicate include",
                index_path.display()
            )));
        }
        let fragment: Rows = parse(&canonical, "row")?;
        schema(&canonical, fragment.schema)?;
        rows.extend(fragment.row.into_iter().map(Into::into));
    }
    let defects_path = directory.join("defects.toml");
    let defects: Defects = parse(&defects_path, "defect")?;
    schema(&defects_path, defects.schema)?;
    let gaps_path = directory.join("gaps.toml");
    let gaps: Gaps = parse(&gaps_path, "gap")?;
    schema(&gaps_path, gaps.schema)?;
    let drifts_path = directory.join("drift.toml");
    let drifts: Drifts = parse(&drifts_path, "drift")?;
    schema(&drifts_path, drifts.schema)?;
    Ok(Ledgers {
        rows,
        defects: defects.defect.into_iter().map(Into::into).collect(),
        gaps: gaps.gap.into_iter().map(Into::into).collect(),
        drifts: drifts.drift.into_iter().map(Into::into).collect(),
    })
}
