//! Fail-closed checks for independently discovered inventory and run evidence.
use crate::{
    Baseline, Comparison, Difference, DifferenceClass, InventoryRow, ParityVerdict,
    report::MatrixReport,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
};

/// Inputs are discovered independently from the inventory rows.
pub struct CoverageInput<'a> {
    pub required: &'a BTreeSet<String>,
    /// Additional discovered mapping targets that do not each require an inventory row.
    pub known: &'a BTreeSet<String>,
    pub rows: &'a [InventoryRow],
    pub differences: &'a [Difference],
    pub baseline: &'a Baseline,
    /// Actual source revision, inventory revision and executable digest for each product.
    pub observed: &'a BTreeMap<String, (String, String, String)>,
    /// Optional matrix plus its run directory, for validating recorded evidence.
    pub run: Option<(&'a MatrixReport, &'a Path)>,
}

/// Return all coverage failures, in deterministic order. Empty means coverage passed.
pub fn check(input: &CoverageInput<'_>) -> Vec<String> {
    let mut errors = BTreeSet::new();
    let mut ids = BTreeSet::new();
    let mut covered = BTreeSet::new();
    let mut diffs = BTreeMap::new();
    for d in input.differences {
        if d.expected_noko.exit.is_some_and(|exit| exit < 0) {
            errors.insert(format!(
                "difference {} has invalid negative expected exit",
                d.id.0
            ));
        }
        if !matches!(
            (d.expected_noko.exit, d.expected_noko.exit_class.as_deref()),
            (Some(_), None)
                | (
                    None,
                    Some(
                        "success"
                            | "usage"
                            | "failure"
                            | "signaled"
                            | "unverified"
                            | "not-applicable"
                    )
                )
        ) {
            errors.insert(format!(
                "difference {} has invalid expected exit contract",
                d.id.0
            ));
        }
        if diffs.insert(d.id.0.as_str(), d).is_some() {
            errors.insert(format!("duplicate difference {}", d.id.0));
        }
        if !d.case_ids.contains(&d.test)
            || !input.rows.iter().any(|row| row.scenarios.contains(&d.test))
        {
            errors.insert(format!(
                "difference {} test is not assigned to a case and row",
                d.id.0
            ));
        }
        if d.decision_ref.trim().is_empty() || d.test.0.trim().is_empty() {
            errors.insert(format!("difference {} lacks decision_ref or test", d.id.0));
        }
    }
    for row in input.rows {
        if let Some(error) = crate::inventory::riela_addons::kaiba_deferral_error(row) {
            errors.insert(error);
        }
        if !ids.insert(&row.id.0) {
            errors.insert(format!("duplicate row {}", row.id.0));
        }
        let mut refs = Vec::new();
        if let Some(id) = &row.upstream.audit_id {
            refs.push(id.clone());
        }
        if let Some(id) = &row.noko.surface_op_id {
            refs.push(format!("surface:{id}"));
        }
        if let Some(id) = &row.noko.manifest_ref {
            refs.push(id.clone());
        }
        if input.required.contains(&row.id.0) {
            refs.push(row.id.0.clone());
        }
        let mut matched = false;
        for id in refs {
            if input.required.contains(&id) {
                covered.insert(id);
                matched = true;
            } else if input.known.contains(&id) {
                matched = true;
            } else {
                errors.insert(format!("row {} has unknown reference {}", row.id.0, id));
            }
        }
        if !matched {
            errors.insert(format!("orphan row {}", row.id.0));
        }
        let difference = row
            .difference
            .as_ref()
            .and_then(|id| diffs.get(id.0.as_str()).copied());
        if row.difference.is_some() && difference.is_none() {
            errors.insert(format!("row {} has missing difference", row.id.0));
        }
        if row.comparison == Comparison::Difference
            && !difference.is_some_and(|d| {
                row.scenarios
                    .iter()
                    .any(|scenario| d.case_ids.contains(scenario))
            })
        {
            errors.insert(format!(
                "row {} difference lacks an assigned difference case",
                row.id.0
            ));
        }
        if row.comparison == Comparison::Deferred
            && !difference.is_some_and(|d| d.class == DifferenceClass::Impl11Deferred)
        {
            errors.insert(format!(
                "row {} deferred without impl11-deferred difference",
                row.id.0
            ));
        }
        if row.upstream.entry.contains("UNREVIEWED") || row.noko.entry.contains("UNREVIEWED") {
            errors.insert(format!("row {} has unreviewed mapping", row.id.0));
        }
        if row.platforms.is_empty() {
            errors.insert(format!("row {} has no platforms", row.id.0));
        }
        if row.scenarios.is_empty() {
            errors.insert(format!("row {} has no scenarios", row.id.0));
        }
    }
    for missing in input.required.difference(&covered) {
        errors.insert(format!("missing row for {missing}"));
    }
    for product in [&input.baseline.noko, &input.baseline.riela]
        .into_iter()
        .chain(input.baseline.companions.iter())
    {
        if product.name == "noko" && product.sha256 == "per-run" {
            continue;
        }
        match input.observed.get(&product.name) {
            Some((source, inventory, digest))
                if product.sha256.len() == 64
                    && product.sha256.bytes().all(|b| b.is_ascii_hexdigit())
                    && source == &product.source_rev
                    && inventory == &product.inventory_rev
                    && digest.eq_ignore_ascii_case(&product.sha256) => {}
            _ => {
                errors.insert(format!("stale baseline {}", product.name));
            }
        }
    }
    if let Some((matrix, run)) = input.run {
        for row in input.rows {
            for case in &row.scenarios {
                let entries: Vec<_> = matrix
                    .cases
                    .iter()
                    .filter(|entry| entry.case == *case)
                    .collect();
                if entries.is_empty() {
                    errors.insert(format!("case {} missing evidence", case.0));
                }
                for entry in entries {
                    let mut revisions = vec![(&entry.revisions.noko, &input.baseline.noko)];
                    if let Some(riela) = &entry.revisions.riela {
                        revisions.push((riela, &input.baseline.riela));
                    } else if row.comparison != Comparison::NokoContract {
                        errors.insert(format!("case {} has missing Riela provenance", case.0));
                    }
                    for (recorded, pinned) in revisions {
                        let per_run = pinned.name == "noko" && pinned.sha256 == "per-run";
                        let valid_record = if per_run {
                            !recorded.revision.is_empty()
                                && recorded.sha256.len() == 64
                                && recorded.sha256.bytes().all(|b| b.is_ascii_hexdigit())
                        } else {
                            recorded.revision == pinned.source_rev
                                && recorded.sha256.eq_ignore_ascii_case(&pinned.sha256)
                        };
                        if !valid_record {
                            errors.insert(format!(
                                "case {} has stale provenance for {}",
                                case.0, pinned.name
                            ));
                        }
                    }
                    if matches!(
                        entry.verdict,
                        ParityVerdict::Mismatch { .. } | ParityVerdict::Inconclusive { .. }
                    ) {
                        errors.insert(format!("case {} has failing verdict", case.0));
                    }
                    if let ParityVerdict::IntendedDifference { difference }
                    | ParityVerdict::ProposedDifference { difference } = &entry.verdict
                        && row.difference.as_ref() != Some(difference)
                    {
                        errors.insert(format!("case {} has unapproved difference", case.0));
                    }
                    let mut required_paths =
                        vec![(&entry.evidence_paths.noko, &input.baseline.noko)];
                    if row.comparison != Comparison::NokoContract {
                        required_paths.push((&entry.evidence_paths.riela, &input.baseline.riela));
                    }
                    for (path, product) in required_paths {
                        if !path.as_ref().is_some_and(|p| {
                            let digest = if product.name == "noko" && product.sha256 == "per-run" {
                                &entry.revisions.noko.sha256
                            } else {
                                &product.sha256
                            };
                            valid_evidence(run, p, &case.0, product, digest)
                        }) {
                            errors.insert(format!(
                                "case {} missing evidence or invalid evidence for {}",
                                case.0, product.name
                            ));
                        }
                    }
                }
            }
        }
        for d in input.differences {
            if !matrix.cases.iter().any(|e| {
                e.case == d.test
                    && matches!(
                        e.verdict,
                        ParityVerdict::Pass
                            | ParityVerdict::IntendedDifference { .. }
                            | ParityVerdict::ProposedDifference { .. }
                    )
            }) {
                errors.insert(format!("difference {} test not executed", d.id.0));
            }
        }
    }
    errors.into_iter().collect()
}

fn valid_evidence(
    root: &Path,
    path: &Path,
    case: &str,
    product: &crate::PinnedProduct,
    digest: &str,
) -> bool {
    let candidate: PathBuf = if path.is_absolute() {
        path.to_owned()
    } else {
        root.join(path)
    };
    let (Ok(root), Ok(candidate)) = (root.canonicalize(), candidate.canonicalize()) else {
        return false;
    };
    if !candidate.starts_with(root) || !candidate.is_file() {
        return false;
    }
    let Ok(bytes) = std::fs::read(candidate) else {
        return false;
    };
    let Ok(evidence) = serde_json::from_slice::<crate::CaseEvidence>(&bytes) else {
        return false;
    };
    evidence.case_id.0 == case
        && evidence.product == product.name
        && evidence.binary_sha256.eq_ignore_ascii_case(digest)
        && !evidence.steps.is_empty()
}
