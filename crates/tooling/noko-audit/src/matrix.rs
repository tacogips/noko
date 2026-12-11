//! Validation of revision-bound cutover evidence and sign-off.
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
    fs,
    path::{Component, Path},
};

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Matrix {
    pub area: Vec<Area>,
}
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Area {
    pub name: String,
    pub gate: Vec<Gate>,
}
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Gate {
    pub id: String,
    pub command: String,
    pub evidence: Vec<String>,
    pub required: bool,
    pub waiver_ref: Option<String>,
}
#[derive(Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Signoff {
    pub owner: String,
    pub date: String,
    pub revision: String,
    pub matrix_sha256: String,
    pub waivers: Vec<String>,
}

/// Whether a decision identifier occurs as a complete token in the decision record.
#[must_use]
pub fn decision_exists(decisions: &str, reference: &str) -> bool {
    !reference.is_empty()
        && decisions
            .split(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '_'))
            .any(|s| s == reference)
}
/// Verify a gate's evidence or its explicitly recorded waiver.
#[must_use]
pub fn gate_satisfied(gate: &Gate, root: &Path, head: &str, decisions: &str) -> bool {
    if let Some(reference) = &gate.waiver_ref {
        return decision_exists(decisions, reference);
    }
    !gate.evidence.is_empty()
        && gate.evidence.iter().all(|file| {
            let path = Path::new(file);
            if !path.components().all(|c| matches!(c, Component::Normal(_))) {
                return false;
            }
            let Ok(log) = fs::read_to_string(root.join(path)) else {
                return false;
            };
            if !log.ends_with('\n') {
                return false;
            }
            let mut lines = log.lines();
            lines.next().map(str::trim_end) == Some(gate.command.trim_end())
                && lines.next() == Some(format!("REVISION={head}").as_str())
                && lines.last() == Some("EXIT_STATUS=0")
        })
}
/// Return identifiers of required gates whose evidence is unsatisfied.
#[must_use]
pub fn unsatisfied(matrix: &Matrix, root: &Path, head: &str, decisions: &str) -> Vec<String> {
    let mut missing = Vec::new();
    let mut ids = BTreeSet::new();
    if matrix.area.is_empty() || head.is_empty() {
        missing.push("invalid-matrix".into());
    }
    for area in &matrix.area {
        if area.name.trim().is_empty() || area.gate.is_empty() {
            missing.push("invalid-matrix".into());
        }
        for gate in &area.gate {
            if gate.id.trim().is_empty() || gate.command.trim().is_empty() || !ids.insert(&gate.id)
            {
                missing.push("invalid-matrix".into());
            }
            if gate.required && !gate_satisfied(gate, root, head, decisions) {
                missing.push(gate.id.clone());
            }
        }
    }
    missing
}
/// Check the owner record; a wholly empty record means no sign-off yet.
pub fn validate_signoff(
    signoff: &Signoff,
    matrix_bytes: &[u8],
    matrix: &Matrix,
    missing: &[String],
    head: &str,
    decisions: &str,
) -> Result<bool, String> {
    if signoff.owner.is_empty()
        && signoff.date.is_empty()
        && signoff.revision.is_empty()
        && signoff.matrix_sha256.is_empty()
        && signoff.waivers.is_empty()
    {
        return Ok(false);
    }
    let required_waivers: BTreeSet<&str> = matrix
        .area
        .iter()
        .flat_map(|area| &area.gate)
        .filter_map(|gate| gate.waiver_ref.as_deref())
        .collect();
    let supplied_waivers: BTreeSet<&str> = signoff.waivers.iter().map(String::as_str).collect();
    if supplied_waivers.len() != signoff.waivers.len()
        || required_waivers != supplied_waivers
        || signoff.owner.is_empty()
        || signoff.date.is_empty()
        || signoff.revision != head
        || !missing.is_empty()
        || signoff.matrix_sha256
            != Sha256::digest(matrix_bytes)
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect::<String>()
        || signoff
            .waivers
            .iter()
            .any(|w| !decision_exists(decisions, w))
    {
        return Err("invalid or premature sign-off".into());
    }
    Ok(true)
}
