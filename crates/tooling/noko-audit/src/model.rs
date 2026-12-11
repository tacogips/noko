//! Pure executable counterpart of Audit.TraceabilityCompleteness.

macro_rules! domain_enum {
    ($name:ident { $($variant:ident),+ $(,)? }) => {
        #[derive(Clone, Copy, Debug, PartialEq, Eq)]
        pub enum $name { $($variant),+ }
    };
}
domain_enum!(SourceOrigin { Riela, Vemna, Both });
domain_enum!(AuditCategory {
    Subsystem,
    CliCommand,
    WorkflowFeature,
    OfficialPlugin,
    DesktopView,
    UpstreamDefect
});
domain_enum!(Disposition {
    Ported,
    Replaced,
    Remediated,
    Excluded
});
domain_enum!(ExclusionReason {
    Kaiba,
    Monja,
    CShim,
    TauriWailsWebView,
    DeadAppKit,
    DeprecatedAlias,
    AppleStandaloneOnlyD16,
    DeadGraphqlStub,
    SupersededD25,
    DeferredPhase8
});
domain_enum!(DefectStatus {
    Remediated,
    WaivedByOwner
});
domain_enum!(GapSeverity {
    Blocker,
    Major,
    Minor
});
domain_enum!(GapStatus {
    Open,
    Fixed,
    Accepted
});
domain_enum!(DriftStatus {
    Pending,
    Adopted,
    Ignored
});

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TraceRow {
    pub id: String,
    pub origin: SourceOrigin,
    pub category: AuditCategory,
    pub disposition: Disposition,
    pub exclusion_reason: Option<ExclusionReason>,
    pub rust_targets: Vec<String>,
    pub plan_ref: Option<String>,
    pub test_evidence: Vec<String>,
    pub lean_spec: Option<String>,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DefectRow {
    pub id: String,
    pub upstream_ref: String,
    pub status: DefectStatus,
    pub remediation_ref: String,
    pub verifier_ref: String,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GapRow {
    pub id: String,
    pub severity: GapSeverity,
    pub status: GapStatus,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DriftRow {
    pub tree: String,
    pub status: DriftStatus,
}

// Only this crate can construct a snapshot. Required sets are never supplied by a ledger.
#[derive(Clone, Debug)]
pub struct AuditSnapshot {
    pub(crate) required_ids: Vec<String>,
    pub(crate) required_defect_ids: Vec<String>,
    pub(crate) rows: Vec<TraceRow>,
    pub(crate) defects: Vec<DefectRow>,
    pub(crate) gaps: Vec<GapRow>,
    pub(crate) drifts: Vec<DriftRow>,
    pub(crate) formal_clean: bool,
    pub(crate) archtest_clean: bool,
    pub(crate) supply_chain_clean: bool,
}
#[must_use]
pub fn valid_trace_row(r: &TraceRow) -> bool {
    !r.id.is_empty()
        && if r.disposition == Disposition::Excluded {
            r.exclusion_reason.is_some()
        } else {
            !matches!(
                r.exclusion_reason,
                Some(ExclusionReason::SupersededD25 | ExclusionReason::DeferredPhase8)
            ) && !r.rust_targets.is_empty()
                && r.plan_ref.is_some()
                && !r.test_evidence.is_empty()
        }
}
#[must_use]
pub fn valid_defect_row(d: &DefectRow) -> bool {
    !d.id.is_empty()
        && !d.upstream_ref.is_empty()
        && !d.remediation_ref.is_empty()
        && !d.verifier_ref.is_empty()
}
#[must_use]
pub fn count_rows_for(rows: &[TraceRow], id: &str) -> usize {
    rows.iter().filter(|r| r.id == id).count()
}
#[must_use]
pub fn no_duplicate_row_ids(rows: &[TraceRow]) -> bool {
    rows.iter().all(|r| count_rows_for(rows, &r.id) == 1)
}
#[must_use]
pub fn exactly_one_valid_row(rows: &[TraceRow], id: &str) -> bool {
    count_rows_for(rows, id) == 1
        && rows
            .iter()
            .filter(|r| r.id == id && valid_trace_row(r))
            .count()
            == 1
}
#[must_use]
pub fn all_required_covered(required: &[String], rows: &[TraceRow]) -> bool {
    required.iter().all(|id| exactly_one_valid_row(rows, id))
}
#[must_use]
pub fn count_defects_for(defects: &[DefectRow], id: &str) -> usize {
    defects.iter().filter(|d| d.id == id).count()
}
#[must_use]
pub fn no_duplicate_defect_ids(defects: &[DefectRow]) -> bool {
    defects
        .iter()
        .all(|d| count_defects_for(defects, &d.id) == 1)
}
#[must_use]
pub fn exactly_one_valid_defect_row(defects: &[DefectRow], id: &str) -> bool {
    count_defects_for(defects, id) == 1
        && defects
            .iter()
            .filter(|d| d.id == id && valid_defect_row(d))
            .count()
            == 1
}
#[must_use]
pub fn all_required_defects_covered(required: &[String], defects: &[DefectRow]) -> bool {
    required
        .iter()
        .all(|id| exactly_one_valid_defect_row(defects, id))
}
#[must_use]
pub fn has_open_blocker(gaps: &[GapRow]) -> bool {
    gaps.iter()
        .any(|g| g.severity == GapSeverity::Blocker && g.status == GapStatus::Open)
}
#[must_use]
pub fn has_pending_drift(drifts: &[DriftRow]) -> bool {
    drifts.iter().any(|d| d.status == DriftStatus::Pending)
}
#[must_use]
pub fn cutover_ready(s: &AuditSnapshot) -> bool {
    no_duplicate_row_ids(&s.rows)
        && s.rows.iter().all(valid_trace_row)
        && all_required_covered(&s.required_ids, &s.rows)
        && no_duplicate_defect_ids(&s.defects)
        && all_required_defects_covered(&s.required_defect_ids, &s.defects)
        && s.defects.iter().all(valid_defect_row)
        && !has_open_blocker(&s.gaps)
        && !has_pending_drift(&s.drifts)
        && s.formal_clean
        && s.archtest_clean
        && s.supply_chain_clean
}
#[must_use]
pub fn surface_missing(
    upstream: &[String],
    got: &[String],
    rename: &dyn Fn(&str) -> String,
    excluded: &[String],
) -> Vec<String> {
    upstream
        .iter()
        .filter(|u| !excluded.contains(u) && !got.contains(&rename(u)))
        .cloned()
        .collect()
}
#[cfg(test)]
mod tests;
