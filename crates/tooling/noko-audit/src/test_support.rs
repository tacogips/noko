//! Constructors for bounded tests; not part of the production audit path.

use crate::{
    AuditCategory, AuditSnapshot, DefectRow, DefectStatus, Disposition, DriftRow, DriftStatus,
    ExclusionReason, GapRow, GapSeverity, GapStatus, SourceOrigin, TraceRow,
};

/// Inputs for constructing a synthetic audit snapshot.
#[derive(Default)]
pub struct SnapshotForTests {
    pub required_ids: Vec<String>,
    pub required_defect_ids: Vec<String>,
    pub rows: Vec<TraceRow>,
    pub defects: Vec<DefectRow>,
    pub gaps: Vec<GapRow>,
    pub drifts: Vec<DriftRow>,
    pub formal_clean: bool,
    pub archtest_clean: bool,
    pub supply_chain_clean: bool,
}

/// Constructs a synthetic snapshot without reading inventories.
#[must_use]
pub fn snapshot_for_tests(input: SnapshotForTests) -> AuditSnapshot {
    AuditSnapshot {
        required_ids: input.required_ids,
        required_defect_ids: input.required_defect_ids,
        rows: input.rows,
        defects: input.defects,
        gaps: input.gaps,
        drifts: input.drifts,
        formal_clean: input.formal_clean,
        archtest_clean: input.archtest_clean,
        supply_chain_clean: input.supply_chain_clean,
    }
}

/// Constructs a trace row with fixed, irrelevant origin and category.
#[must_use]
pub fn trace_row_for_tests(
    id: &str,
    disposition: Disposition,
    reason: Option<ExclusionReason>,
    targets: Vec<String>,
    plan: Option<String>,
    tests: Vec<String>,
) -> TraceRow {
    TraceRow {
        id: id.into(),
        origin: SourceOrigin::Riela,
        category: AuditCategory::Subsystem,
        disposition,
        exclusion_reason: reason,
        rust_targets: targets,
        plan_ref: plan,
        test_evidence: tests,
        lean_spec: None,
    }
}

/// Constructs a defect row with a fixed status.
#[must_use]
pub fn defect_row_for_tests(
    id: &str,
    upstream: &str,
    remediation: &str,
    verifier: &str,
) -> DefectRow {
    DefectRow {
        id: id.into(),
        upstream_ref: upstream.into(),
        status: DefectStatus::Remediated,
        remediation_ref: remediation.into(),
        verifier_ref: verifier.into(),
    }
}

/// Constructs a gap row.
#[must_use]
pub fn gap_row_for_tests(id: &str, severity: GapSeverity, status: GapStatus) -> GapRow {
    GapRow {
        id: id.into(),
        severity,
        status,
    }
}

/// Constructs a drift row.
#[must_use]
pub fn drift_row_for_tests(tree: &str, status: DriftStatus) -> DriftRow {
    DriftRow {
        tree: tree.into(),
        status,
    }
}
