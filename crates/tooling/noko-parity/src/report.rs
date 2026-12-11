//! Deterministic machine-readable and human-readable parity reports.

use crate::{CaseId, ComparisonRule, ParityVerdict};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Revision and binary digest identifying a product used for a comparison.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProductRevision {
    pub revision: String,
    pub sha256: String,
}

/// Product revisions used by a case.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Revisions {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub riela: Option<ProductRevision>,
    pub noko: ProductRevision,
}

/// Paths to evidence retained for both products. Missing evidence remains explicit.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EvidencePaths {
    pub riela: Option<PathBuf>,
    pub noko: Option<PathBuf>,
}

/// A single case and platform in the sign-off matrix.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MatrixEntry {
    pub case: CaseId,
    pub platform: String,
    pub revisions: Revisions,
    pub verdict: ParityVerdict,
    #[serde(default)]
    pub comparisons: Vec<ComparisonRule>,
    #[serde(default)]
    pub step_differences: Vec<crate::DifferenceId>,
    pub evidence_paths: EvidencePaths,
}

/// A stable report suitable for writing to the sign-off matrix.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MatrixReport {
    pub cases: Vec<MatrixEntry>,
}

impl MatrixReport {
    /// Sort entries by case and platform, with a deterministic tie breaker for duplicates.
    pub fn new(mut cases: Vec<MatrixEntry>) -> Result<Self, serde_json::Error> {
        let mut keyed = cases
            .drain(..)
            .map(|entry| Ok((serde_json::to_string(&entry)?, entry)))
            .collect::<Result<Vec<_>, serde_json::Error>>()?;
        keyed.sort_by(|(left_json, left), (right_json, right)| {
            (&left.case.0, &left.platform, left_json).cmp(&(
                &right.case.0,
                &right.platform,
                right_json,
            ))
        });
        Ok(Self {
            cases: keyed.into_iter().map(|(_, entry)| entry).collect(),
        })
    }

    /// Render the matrix as pretty JSON with a trailing newline.
    pub fn to_json(&self) -> Result<String, serde_json::Error> {
        let mut json = serde_json::to_string_pretty(self)?;
        json.push('\n');
        Ok(json)
    }

    /// Render a compact summary with every verdict and case represented.
    #[must_use]
    pub fn summary(&self) -> String {
        use std::fmt::Write as _;

        let mut pass = 0;
        let mut intended = 0;
        let mut proposed = 0;
        let mut mismatch = 0;
        let mut inconclusive = 0;
        let mut output = String::from("Parity matrix\n\n");
        let mut proposed_cases = std::collections::BTreeMap::<&str, Vec<&str>>::new();
        for entry in &self.cases {
            let verdict = match &entry.verdict {
                ParityVerdict::Pass => {
                    pass += 1;
                    "Pass".to_owned()
                }
                ParityVerdict::IntendedDifference { difference } => {
                    intended += 1;
                    format!("IntendedDifference ({})", difference.0)
                }
                ParityVerdict::ProposedDifference { difference } => {
                    proposed += 1;
                    proposed_cases
                        .entry(&difference.0)
                        .or_default()
                        .push(&entry.case.0);
                    format!("IntendedDifference(proposed) ({})", difference.0)
                }
                ParityVerdict::Mismatch { field, .. } => {
                    mismatch += 1;
                    format!("Mismatch ({field})")
                }
                ParityVerdict::Inconclusive { reason } => {
                    inconclusive += 1;
                    format!("Inconclusive ({reason})")
                }
            };
            let _ = writeln!(output, "{} [{}]: {verdict}", entry.case.0, entry.platform);
            for difference in &entry.step_differences {
                let _ = writeln!(output, "  step override: {}", difference.0);
            }
            for rule in &entry.comparisons {
                if rule.rule == "fs-changes" {
                    let _ = writeln!(
                        output,
                        "  {}: {} (snapshot steps {} -> {})",
                        rule.rule,
                        rule.projection,
                        rule.before_step
                            .map_or_else(|| "unspecified".into(), |step| step.to_string()),
                        rule.after_step
                            .map_or_else(|| "unspecified".into(), |step| step.to_string())
                    );
                } else {
                    let _ = writeln!(output, "  {}: {}", rule.rule, rule.projection);
                }
            }
        }
        let _ = writeln!(
            output,
            "\nPass: {pass}; IntendedDifference: {intended}; Proposed: {proposed}; Mismatch: {mismatch}; Inconclusive: {inconclusive}"
        );
        if !proposed_cases.is_empty() {
            let _ = writeln!(output, "\nProposed differences awaiting ratification:");
            for (difference, cases) in proposed_cases {
                let _ = writeln!(output, "  {difference}: {}", cases.join(", "));
            }
        }
        output
    }
}
