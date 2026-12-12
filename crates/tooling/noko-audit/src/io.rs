//! Source verification and external representation. Fail closed if an inventory is unavailable.
use crate::{AuditSnapshot, DefectRow, DriftRow, FrozenInventory, GapRow, TraceRow, cutover_ready};
use serde::{Deserialize, Serialize};
use std::{fmt, fs, path::Path};

#[derive(Clone, Debug, Default)]
pub struct Ledgers {
    pub rows: Vec<TraceRow>,
    pub defects: Vec<DefectRow>,
    pub gaps: Vec<GapRow>,
    pub drifts: Vec<DriftRow>,
}
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct GateEvidence {
    pub formal_clean: bool,
    pub archtest_clean: bool,
    pub supply_chain_clean: bool,
}
#[derive(Clone, Debug, Serialize)]
pub struct AuditReport {
    pub ready: bool,
    pub missing_ids: Vec<String>,
    pub missing_defect_ids: Vec<String>,
    pub duplicate_row_ids: Vec<String>,
    pub invalid_row_ids: Vec<String>,
    pub duplicate_defect_ids: Vec<String>,
    pub invalid_defect_ids: Vec<String>,
    pub open_blocker_ids: Vec<String>,
    pub pending_drift_trees: Vec<String>,
    pub failed_gates: Vec<String>,
    pub unverified_target_ids: Vec<String>,
    pub unverified_plan_ids: Vec<String>,
    pub unverified_test_ids: Vec<String>,
    pub invalid_waiver_ids: Vec<String>,
}
#[derive(Debug)]
pub struct AuditError(pub String);
impl fmt::Display for AuditError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for AuditError {}
fn read(path: &Path) -> Result<String, AuditError> {
    fs::read_to_string(path).map_err(|e| AuditError(format!("{}: {e}", path.display())))
}
fn section(text: &str, n: usize) -> Result<&str, AuditError> {
    let start = format!("## {n}.");
    let mut lines = text.split_inclusive('\n');
    let mut offset = 0;
    let mut begin = None;
    for line in lines.by_ref() {
        if line.starts_with(&start) {
            begin = Some(offset + line.len());
            break;
        }
        offset += line.len();
    }
    let begin = begin.ok_or_else(|| AuditError(format!("missing section {n}")))?;
    let tail = &text[begin..];
    let end = tail.find("\n## ").unwrap_or(tail.len());
    Ok(&tail[..end])
}
// Exact legacy leaf IDs remain required in the ledger, even where D25, D12,
// D14, or the owner exclusions remove the old CLI surface. Workflow run is
// retained as an undocumented upstream leaf, pending its ledger disposition.
const LEGACY_CLI_EXCLUSIONS: &[&str] = &[
    "cli:graphql note-document",
    "cli:workflow run",
    "cli:remote add",
    "cli:remote list",
    "cli:remote show",
    "cli:remote remove",
    "cli:remote use",
    "cli:ask",
    "cli:ask list",
    "cli:ask show",
    "cli:ask cancel",
    "cli:ask confirm",
    "cli:ask dismiss",
    "cli:ask remove",
    "cli:ask tool-server",
    "cli:serve pairing mint",
    "cli:serve pairing list",
    "cli:serve pairing revoke",
    "cli:bot create",
    "cli:bot list",
    "cli:bot show",
    "cli:bot update",
    "cli:bot pause",
    "cli:bot resume",
    "cli:bot remove",
    "cli:bot pin",
    "cli:bot unpin",
    "cli:bot move",
    "cli:bot snooze",
    "cli:bot unsnooze",
    "cli:bot settle",
    "cli:bot unsettle",
    "cli:bot activity",
    "cli:bot answer",
    "cli:bot memory show",
    "cli:bot memory export",
    "cli:bot memory edit",
    "cli:bot memory history",
    "cli:bot memory diff",
    "cli:bot memory undo",
    "cli:bot feedback",
    "cli:bot job run",
    "cli:bot job list",
    "cli:bot suggestion list",
    "cli:bot suggestion accept",
    "cli:bot suggestion dismiss",
    "cli:worker",
    "cli:worker status",
    "cli:kaiba instance list",
    "cli:kaiba instance show",
    "cli:kaiba instance add",
    "cli:kaiba instance update",
    "cli:kaiba instance remove",
    "cli:kaiba instance test",
    "cli:kaiba instance set-default",
    "cli:gateway list",
    "cli:gateway gmail",
    "cli:gateway x",
    "cli:gateway apple",
    "cli:gateway wrike",
    "cli:gateway notion",
    "cli:gateway google-service",
    "cli:gateway google-analytics",
    "cli:gateway google-docs",
    "cli:gateway google-sheets",
    "cli:gateway google-drive",
];
/// Extract the live Noko command and release inventory.
pub fn live_noko_ids(noko_root: &Path) -> Result<Vec<String>, AuditError> {
    let text = read(&noko_root.join("design-docs/specs/command.md"))?;
    let commands = section(&text, 4)?;
    let mut ids = crate::cli::documented_commands(commands)?;
    ids.extend(crate::cli::documented_units(section(&text, 5)?)?);
    if !text.contains("`noko version`") {
        return Err(AuditError("missing documented version command".into()));
    }
    ids.push("cli:version".into());
    for expected in ["voice listen", "voice devices"] {
        let line = commands
            .lines()
            .find(|line| line.starts_with('|') && line.contains(&format!("`{expected}`")))
            .ok_or_else(|| AuditError(format!("missing CLI command: {expected}")))?;
        let cell = line
            .split('`')
            .nth(1)
            .ok_or_else(|| AuditError("malformed CLI command".into()))?;
        let _parsed = crate::cli::command_cell(&format!("`{cell}`"))?;
    }
    ids.sort();
    ids.dedup();
    Ok(ids)
}

/// Combine the frozen inventory and independently checked live surface.
pub fn extract_required_ids(
    noko_root: &Path,
    frozen: &FrozenInventory,
) -> Result<Vec<String>, AuditError> {
    let live = live_noko_ids(noko_root)?;
    let documented = live
        .iter()
        .filter(|id| id.starts_with("cli:"))
        .cloned()
        .collect::<Vec<_>>();
    let excluded = LEGACY_CLI_EXCLUSIONS
        .iter()
        .map(|id| (*id).to_owned())
        .collect::<Vec<_>>();
    let missing = crate::surface_missing(
        &frozen.surface_cli,
        &documented,
        &|id| match id {
            "cli:workflow package" => "cli:package list".to_owned(),
            "cli:workflow version" => "cli:workflow version show".to_owned(),
            "cli:package registry" => "cli:package registry list".to_owned(),
            "cli:loop baseline" => "cli:loop baseline show".to_owned(),
            _ => id.to_owned(),
        },
        &excluded,
    );
    if !missing.is_empty() {
        return Err(AuditError(format!(
            "unmapped upstream CLI commands: {missing:?}"
        )));
    }
    let mut ids = frozen.ids.clone();
    ids.extend(frozen.surface_cli.iter().cloned());
    ids.extend(live);
    ids.sort();
    ids.dedup();
    Ok(ids)
}
fn has_unique_ledger_row(text: &str, id: &str) -> bool {
    text.lines()
        .filter_map(|line| {
            let cell = line
                .trim_start()
                .strip_prefix('|')?
                .split('|')
                .next()?
                .trim();
            Some(cell.trim_matches(|c| c == '`' || c == '*').trim())
        })
        .filter(|cell| *cell == id)
        .count()
        == 1
}
/// Extract and validate independently authored defect ledgers.
pub fn extract_required_defect_ids(noko_root: &Path) -> Result<Vec<String>, AuditError> {
    let mut ids = Vec::new();
    for (prefix, count) in [("F", 11), ("P", 17)] {
        for n in 1..=count {
            ids.push(format!("{prefix}{n}"));
        }
    }
    let wave2 = read(&noko_root.join("design-docs/specs/design-aiagents-acp.md"))?;
    let wave2 = section(&wave2, 6)?;
    for (i, label) in [
        "Environment variable defaults",
        "--permissions",
        "ACP unbounded line buffer",
        "ACP unaddressed error responses",
        "GraphQL validator bugs",
        "Google OAuth client endpoints",
        "OAuth loopback",
        "Codex isolated",
        "Codex `auth.json`",
        "HTTP turn",
    ]
    .iter()
    .enumerate()
    {
        if wave2
            .lines()
            .filter(|line| {
                let mut cells = line.strip_prefix('|').unwrap_or("").split('|');
                let first = cells.next().unwrap_or("").trim();
                first.contains(label)
                    && line
                        .rsplit('|')
                        .nth(1)
                        .is_some_and(|cell| cell.contains("D21"))
            })
            .count()
            != 1
        {
            return Err(AuditError(format!("missing Wave 2 source row {label}")));
        }
        ids.push(format!("W2-D21-{:02}", i + 1));
    }
    for (file, sec, prefix, count) in [
        ("design-plugins-google-productivity.md", 5, "D21-", 12),
        ("design-plugins-social-web-apple.md", 8, "W4-D21-", 12),
        ("design-workflow-runner.md", 12, "U-P4-", 10),
        ("design-work-pkg-registry.md", 9, "D21-W6-", 10),
        ("design-server-cli-bots-ask.md", 11, "U-P6-", 11),
        ("design-server-cli-bots-ask.md", 11, "U-P7-", 13),
        ("design-gpui-desktop.md", 8, "U-P8-", 4),
    ] {
        let content = read(&noko_root.join("design-docs/specs").join(file))?;
        let text = section(&content, sec)?;
        for n in 1..=count {
            let id = format!("{prefix}{n:02}");
            if !has_unique_ledger_row(text, &id) {
                return Err(AuditError(format!("missing source defect {id} in {file}")));
            }
            ids.push(id);
        }
    }
    Ok(ids)
}
/// Audit the frozen and live inventories.
pub fn audit(
    noko_root: &Path,
    frozen: &FrozenInventory,
    ledgers: &Ledgers,
    gates: &GateEvidence,
) -> Result<AuditReport, AuditError> {
    let required_ids = extract_required_ids(noko_root, frozen)?;
    let required_defect_ids = extract_required_defect_ids(noko_root)?;
    Ok(report(AuditSnapshot {
        required_ids,
        required_defect_ids,
        rows: ledgers.rows.clone(),
        defects: ledgers.defects.clone(),
        gaps: ledgers.gaps.clone(),
        drifts: ledgers.drifts.clone(),
        formal_clean: gates.formal_clean,
        archtest_clean: gates.archtest_clean,
        supply_chain_clean: gates.supply_chain_clean,
    }))
}

/// Audit inventories and verify file-backed ledger evidence.
pub fn audit_with_evidence(
    noko_root: &Path,
    frozen: &FrozenInventory,
    ledgers: &Ledgers,
    gates: &GateEvidence,
    evidence: &crate::EvidenceInputs,
) -> Result<AuditReport, AuditError> {
    let mut report = audit(noko_root, frozen, ledgers, gates)?;
    let findings = crate::evidence::verify(noko_root, ledgers, evidence)?;
    report.unverified_target_ids = findings.targets;
    report.unverified_plan_ids = findings.plans;
    report.unverified_test_ids = findings.tests;
    report.invalid_waiver_ids = findings.waivers;
    report.ready &= report.unverified_target_ids.is_empty()
        && report.unverified_plan_ids.is_empty()
        && report.unverified_test_ids.is_empty()
        && report.invalid_waiver_ids.is_empty();
    Ok(report)
}

fn report(snapshot: AuditSnapshot) -> AuditReport {
    fn sorted_unique(mut ids: Vec<String>) -> Vec<String> {
        ids.sort();
        ids.dedup();
        ids
    }
    let missing_ids = snapshot
        .required_ids
        .iter()
        .filter(|id| !crate::exactly_one_valid_row(&snapshot.rows, id))
        .cloned()
        .collect();
    let missing_defect_ids = snapshot
        .required_defect_ids
        .iter()
        .filter(|id| !crate::exactly_one_valid_defect_row(&snapshot.defects, id))
        .cloned()
        .collect();
    let duplicate_row_ids = sorted_unique(
        snapshot
            .rows
            .iter()
            .filter(|row| crate::count_rows_for(&snapshot.rows, &row.id) > 1)
            .map(|row| row.id.clone())
            .collect(),
    );
    let invalid_row_ids = sorted_unique(
        snapshot
            .rows
            .iter()
            .filter(|row| !crate::valid_trace_row(row))
            .map(|row| row.id.clone())
            .collect(),
    );
    let duplicate_defect_ids = sorted_unique(
        snapshot
            .defects
            .iter()
            .filter(|row| crate::count_defects_for(&snapshot.defects, &row.id) > 1)
            .map(|row| row.id.clone())
            .collect(),
    );
    let invalid_defect_ids = sorted_unique(
        snapshot
            .defects
            .iter()
            .filter(|row| !crate::valid_defect_row(row))
            .map(|row| row.id.clone())
            .collect(),
    );
    let open_blocker_ids = sorted_unique(
        snapshot
            .gaps
            .iter()
            .filter(|row| {
                row.severity == crate::GapSeverity::Blocker && row.status == crate::GapStatus::Open
            })
            .map(|row| row.id.clone())
            .collect(),
    );
    let pending_drift_trees = sorted_unique(
        snapshot
            .drifts
            .iter()
            .filter(|row| row.status == crate::DriftStatus::Pending)
            .map(|row| row.tree.clone())
            .collect(),
    );
    let failed_gates = [
        ("formal", snapshot.formal_clean),
        ("archtest", snapshot.archtest_clean),
        ("supply_chain", snapshot.supply_chain_clean),
    ]
    .into_iter()
    .filter(|(_, clean)| !clean)
    .map(|(name, _)| name.to_owned())
    .collect();
    AuditReport {
        ready: cutover_ready(&snapshot),
        missing_ids,
        missing_defect_ids,
        duplicate_row_ids,
        invalid_row_ids,
        duplicate_defect_ids,
        invalid_defect_ids,
        open_blocker_ids,
        pending_drift_trees,
        failed_gates,
        unverified_target_ids: Vec::new(),
        unverified_plan_ids: Vec::new(),
        unverified_test_ids: Vec::new(),
        invalid_waiver_ids: Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn report_names_extra_invalid_and_duplicate_rows_and_all_blockers() {
        let row = TraceRow {
            id: "extra".into(),
            origin: crate::SourceOrigin::Riela,
            category: crate::AuditCategory::Subsystem,
            disposition: crate::Disposition::Ported,
            exclusion_reason: None,
            rust_targets: vec![],
            plan_ref: None,
            test_evidence: vec![],
            lean_spec: None,
        };
        let defect = DefectRow {
            id: "bad-defect".into(),
            upstream_ref: String::new(),
            status: crate::DefectStatus::Remediated,
            remediation_ref: String::new(),
            verifier_ref: String::new(),
        };
        let snapshot = AuditSnapshot {
            required_ids: vec![],
            required_defect_ids: vec![],
            rows: vec![row.clone(), row],
            defects: vec![defect.clone(), defect],
            gaps: vec![GapRow {
                id: "gap".into(),
                severity: crate::GapSeverity::Blocker,
                status: crate::GapStatus::Open,
            }],
            drifts: vec![DriftRow {
                tree: "tree".into(),
                status: crate::DriftStatus::Pending,
            }],
            formal_clean: false,
            archtest_clean: false,
            supply_chain_clean: false,
        };
        let result = report(snapshot);
        assert!(!result.ready);
        assert_eq!(result.duplicate_row_ids, ["extra"]);
        assert_eq!(result.invalid_row_ids, ["extra"]);
        assert_eq!(result.duplicate_defect_ids, ["bad-defect"]);
        assert_eq!(result.invalid_defect_ids, ["bad-defect"]);
        assert_eq!(result.open_blocker_ids, ["gap"]);
        assert_eq!(result.pending_drift_trees, ["tree"]);
        assert_eq!(result.failed_gates, ["formal", "archtest", "supply_chain"]);
    }
    #[test]
    fn source_ledger_accepts_bold_and_backtick_ids_but_rejects_omission_and_duplicates() {
        let rows = "| **W4-D21-01** | item |\n| `D21-01` | item |\n";
        assert!(has_unique_ledger_row(rows, "W4-D21-01"));
        assert!(has_unique_ledger_row(rows, "D21-01"));
        assert!(!has_unique_ledger_row(rows, "W4-D21-02"));
        assert!(!has_unique_ledger_row(&format!("{rows}{rows}"), "D21-01"));
    }
    #[test]
    fn defect_families_are_required() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let ids = extract_required_defect_ids(&root).unwrap();
        assert_eq!(ids.len(), 110);
        for id in ["F1", "F11", "P1", "P17", "W2-D21-08", "U-P8-04"] {
            assert!(ids.iter().any(|x| x == id));
        }
    }
    #[test]
    fn live_and_frozen_surface() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let ids = live_noko_ids(&root).unwrap();
        assert!(ids.windows(2).all(|w| w[0] < w[1]));
        for id in ["cli:voice listen", "cli:voice devices", "cli:version"] {
            assert!(ids.iter().any(|x| x == id));
        }
        for action in [
            "history",
            "show",
            "diff",
            "update",
            "update-prompt",
            "restore",
            "undo",
            "redo",
            "import",
            "export",
            "prune",
            "purge-history",
        ] {
            assert!(ids.contains(&format!("cli:workflow definition {action}")));
        }
        let mut frozen = FrozenInventory {
            schema: 1,
            decision: String::new(),
            frozen_at: String::new(),
            riela_revision: String::new(),
            vemna_revision: String::new(),
            ids: vec!["test:required".into()],
            addons: vec![],
            surface_cli: vec!["cli:workflow definition update-prompt".into()],
        };
        assert!(
            extract_required_ids(&root, &frozen)
                .unwrap()
                .contains(&"test:required".into())
        );
        for id in ["cli:not-a-command", "cli:workflow definition bogus"] {
            frozen.surface_cli = vec![id.into()];
            assert!(
                extract_required_ids(&root, &frozen)
                    .unwrap_err()
                    .0
                    .contains(id)
            );
        }
        for id in ["cli:workflow package", "cli:ask"] {
            frozen.surface_cli = vec![id.into()];
            assert!(extract_required_ids(&root, &frozen).is_ok());
        }
    }
    #[test]
    fn section_selection_fails_closed_and_stops_at_next_section() {
        let source = "## 5. first\n| row |\n### 5.1 child\nchild\n## 6. next\nother\n";
        let found = section(source, 5).expect("section");
        assert!(found.contains("child"));
        assert!(!found.contains("other"));
        assert!(section(source, 7).is_err());
    }
}
