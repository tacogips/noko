//! Evidence checks that supplement the pure cutover predicate.
use crate::{AuditError, DefectStatus, Disposition, Ledgers};
use std::{
    collections::HashSet,
    fs,
    path::{Component, Path, PathBuf},
};

/// Input files used to verify claims in ledger rows.
#[derive(Clone, Debug)]
pub struct EvidenceInputs {
    pub nextest_list: PathBuf,
}

#[derive(Default)]
pub(crate) struct Findings {
    pub targets: Vec<String>,
    pub plans: Vec<String>,
    pub tests: Vec<String>,
    pub waivers: Vec<String>,
}

fn inside(base: &Path, relative: &str, file: bool) -> bool {
    let path = Path::new(relative);
    if relative.is_empty()
        || path
            .components()
            .any(|c| !matches!(c, Component::Normal(_)))
    {
        return false;
    }
    let Ok(base) = base.canonicalize() else {
        return false;
    };
    let Ok(target) = base.join(path).canonicalize() else {
        return false;
    };
    target.starts_with(base) && (!file || target.is_file())
}

fn nextest_ids(path: &Path) -> Result<HashSet<String>, AuditError> {
    let input =
        fs::read_to_string(path).map_err(|e| AuditError(format!("{}: {e}", path.display())))?;
    // An empty list is useful for a smoke run and contains no test evidence.
    if input.trim().is_empty() {
        return Ok(HashSet::new());
    }
    let value: serde_json::Value = serde_json::from_str(&input)
        .map_err(|e| AuditError(format!("{}: nextest list: {e}", path.display())))?;
    let suites = value
        .get("rust-suites")
        .and_then(serde_json::Value::as_object)
        .ok_or_else(|| AuditError(format!("{}: missing rust-suites", path.display())))?;
    let mut ids = HashSet::new();
    for (binary, suite) in suites {
        let tests = suite
            .get("testcases")
            .and_then(serde_json::Value::as_object)
            .ok_or_else(|| {
                AuditError(format!(
                    "{}: rust-suites.{binary}.testcases missing",
                    path.display()
                ))
            })?;
        ids.extend(tests.keys().map(|name| format!("{binary} {name}")));
    }
    Ok(ids)
}

fn decision_ids(root: &Path) -> Result<HashSet<String>, AuditError> {
    let path = root.join("design-docs/specs/decisions.md");
    let contents =
        fs::read_to_string(&path).map_err(|e| AuditError(format!("{}: {e}", path.display())))?;
    Ok(contents
        .lines()
        .filter_map(|line| {
            let cell = line.trim().strip_prefix('|')?.split('|').next()?.trim();
            let id = cell.split_whitespace().next()?;
            valid_id(id).then(|| id.to_owned())
        })
        .collect())
}
fn valid_id(id: &str) -> bool {
    id.strip_prefix('D')
        .is_some_and(|digits| !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()))
}
fn cites_decision(text: &str, decisions: &HashSet<String>) -> bool {
    text.split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .any(|token| valid_id(token) && decisions.contains(token))
}

pub(crate) fn verify(
    root: &Path,
    ledgers: &Ledgers,
    evidence: &EvidenceInputs,
) -> Result<Findings, AuditError> {
    let tests = nextest_ids(&evidence.nextest_list)?;
    let plan_root = root.join("impl-plans");
    let safe_plan_root = root
        .canonicalize()
        .ok()
        .zip(plan_root.canonicalize().ok())
        .is_some_and(|(root, plans)| plans.starts_with(root));
    let decisions = decision_ids(root)?;
    let mut result = Findings::default();
    for row in &ledgers.rows {
        if row.disposition != Disposition::Excluded
            && row
                .rust_targets
                .iter()
                .any(|target| !inside(root, target, false))
        {
            result.targets.push(row.id.clone());
        }
        if row.plan_ref.as_ref().is_some_and(|reference| {
            let path = reference.split('#').next().unwrap_or("");
            let Some(relative) = path.strip_prefix("impl-plans/") else {
                return true;
            };
            !safe_plan_root || !inside(&plan_root, relative, true)
        }) {
            result.plans.push(row.id.clone());
        }
        if row.test_evidence.iter().any(|id| !tests.contains(id)) {
            result.tests.push(row.id.clone());
        }
    }
    for defect in &ledgers.defects {
        if defect.status == DefectStatus::WaivedByOwner
            && !cites_decision(&defect.remediation_ref, &decisions)
        {
            result.waivers.push(defect.id.clone());
        }
    }
    for ids in [
        &mut result.targets,
        &mut result.plans,
        &mut result.tests,
        &mut result.waivers,
    ] {
        ids.sort();
        ids.dedup();
    }
    Ok(result)
}
