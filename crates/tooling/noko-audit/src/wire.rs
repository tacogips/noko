//! Serialization adapters, kept outside the pure Lean-corresponding model.
use crate::{self as domain, io::Ledgers};
use serde::{Deserialize, Serialize};

macro_rules! wire_enum {
    ($name:ident, $domain:ident { $($(#[$attr:meta])* $variant:ident),+ $(,)? }) => {
        #[derive(Clone, Copy, Debug, Serialize, Deserialize)]
        #[serde(rename_all = "snake_case")]
        pub enum $name { $($(#[$attr])* $variant),+ }
        impl From<$name> for domain::$domain {
            fn from(value: $name) -> Self { match value { $($name::$variant => Self::$variant),+ } }
        }
        impl From<domain::$domain> for $name {
            fn from(value: domain::$domain) -> Self { match value { $(domain::$domain::$variant => Self::$variant),+ } }
        }
    };
}
wire_enum!(Origin, SourceOrigin { Riela, Vemna, Both });
wire_enum!(
    Category,
    AuditCategory {
        Subsystem,
        CliCommand,
        WorkflowFeature,
        OfficialPlugin,
        DesktopView,
        UpstreamDefect
    }
);
wire_enum!(
    Disposition,
    Disposition {
        Ported,
        Replaced,
        Remediated,
        Excluded
    }
);
wire_enum!(
    Exclusion,
    ExclusionReason {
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
    }
);
wire_enum!(
    DefectStatus,
    DefectStatus {
        Remediated,
        WaivedByOwner
    }
);
wire_enum!(
    GapSeverity,
    GapSeverity {
        Blocker,
        Major,
        Minor
    }
);
wire_enum!(
    GapStatus,
    GapStatus {
        Open,
        Fixed,
        Accepted
    }
);
wire_enum!(
    DriftStatus,
    DriftStatus {
        Pending,
        Adopted,
        Ignored
    }
);

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TraceRow {
    pub id: String,
    pub origin: Origin,
    pub category: Category,
    pub disposition: Disposition,
    pub exclusion_reason: Option<Exclusion>,
    pub rust_targets: Vec<String>,
    pub plan_ref: Option<String>,
    pub test_evidence: Vec<String>,
    pub lean_spec: Option<String>,
}
impl From<TraceRow> for domain::TraceRow {
    fn from(r: TraceRow) -> Self {
        Self {
            id: r.id,
            origin: r.origin.into(),
            category: r.category.into(),
            disposition: r.disposition.into(),
            exclusion_reason: r.exclusion_reason.map(Into::into),
            rust_targets: r.rust_targets,
            plan_ref: r.plan_ref,
            test_evidence: r.test_evidence,
            lean_spec: r.lean_spec,
        }
    }
}
impl From<domain::TraceRow> for TraceRow {
    fn from(r: domain::TraceRow) -> Self {
        Self {
            id: r.id,
            origin: r.origin.into(),
            category: r.category.into(),
            disposition: r.disposition.into(),
            exclusion_reason: r.exclusion_reason.map(Into::into),
            rust_targets: r.rust_targets,
            plan_ref: r.plan_ref,
            test_evidence: r.test_evidence,
            lean_spec: r.lean_spec,
        }
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DefectRow {
    pub id: String,
    pub upstream_ref: String,
    pub status: DefectStatus,
    pub remediation_ref: String,
    pub verifier_ref: String,
}
impl From<DefectRow> for domain::DefectRow {
    fn from(r: DefectRow) -> Self {
        Self {
            id: r.id,
            upstream_ref: r.upstream_ref,
            status: r.status.into(),
            remediation_ref: r.remediation_ref,
            verifier_ref: r.verifier_ref,
        }
    }
}
impl From<domain::DefectRow> for DefectRow {
    fn from(r: domain::DefectRow) -> Self {
        Self {
            id: r.id,
            upstream_ref: r.upstream_ref,
            status: r.status.into(),
            remediation_ref: r.remediation_ref,
            verifier_ref: r.verifier_ref,
        }
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GapRow {
    pub id: String,
    pub severity: GapSeverity,
    pub status: GapStatus,
}
impl From<GapRow> for domain::GapRow {
    fn from(r: GapRow) -> Self {
        Self {
            id: r.id,
            severity: r.severity.into(),
            status: r.status.into(),
        }
    }
}
impl From<domain::GapRow> for GapRow {
    fn from(r: domain::GapRow) -> Self {
        Self {
            id: r.id,
            severity: r.severity.into(),
            status: r.status.into(),
        }
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DriftRow {
    pub tree: String,
    pub status: DriftStatus,
}
impl From<DriftRow> for domain::DriftRow {
    fn from(r: DriftRow) -> Self {
        Self {
            tree: r.tree,
            status: r.status.into(),
        }
    }
}
impl From<domain::DriftRow> for DriftRow {
    fn from(r: domain::DriftRow) -> Self {
        Self {
            tree: r.tree,
            status: r.status.into(),
        }
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LedgerRows {
    pub rows: Vec<TraceRow>,
    pub defects: Vec<DefectRow>,
    pub gaps: Vec<GapRow>,
    pub drifts: Vec<DriftRow>,
}
impl From<LedgerRows> for Ledgers {
    fn from(r: LedgerRows) -> Self {
        Self {
            rows: r.rows.into_iter().map(Into::into).collect(),
            defects: r.defects.into_iter().map(Into::into).collect(),
            gaps: r.gaps.into_iter().map(Into::into).collect(),
            drifts: r.drifts.into_iter().map(Into::into).collect(),
        }
    }
}
impl From<Ledgers> for LedgerRows {
    fn from(r: Ledgers) -> Self {
        Self {
            rows: r.rows.into_iter().map(Into::into).collect(),
            defects: r.defects.into_iter().map(Into::into).collect(),
            gaps: r.gaps.into_iter().map(Into::into).collect(),
            drifts: r.drifts.into_iter().map(Into::into).collect(),
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn new_exclusion_reasons_round_trip_and_unknown_reason_fails() {
        for (reason, name) in [
            (domain::ExclusionReason::SupersededD25, "superseded_d25"),
            (domain::ExclusionReason::DeferredPhase8, "deferred_phase8"),
        ] {
            let json = serde_json::to_string(&Exclusion::from(reason)).expect("serialize");
            assert_eq!(json, format!("\"{name}\""));
            let decoded: Exclusion = serde_json::from_str(&json).expect("deserialize");
            assert_eq!(domain::ExclusionReason::from(decoded), reason);
        }
        assert!(serde_json::from_str::<Exclusion>("\"unknownReason\"").is_err());
    }
    #[test]
    fn ledger_json_round_trip_and_unknown_fields() {
        let json = r#"{"rows":[],"defects":[{"id":"d","upstream_ref":"u","status":"waived_by_owner","remediation_ref":"owner","verifier_ref":"v"}],"gaps":[],"drifts":[]}"#;
        let wire: LedgerRows = serde_json::from_str(json).expect("parse");
        let domain: Ledgers = wire.into();
        assert_eq!(
            domain.defects[0].status,
            domain::DefectStatus::WaivedByOwner
        );
        let encoded = serde_json::to_string(&LedgerRows::from(domain)).expect("serialize");
        assert!(serde_json::from_str::<LedgerRows>(&encoded).is_ok());
        assert!(
            serde_json::from_str::<LedgerRows>(
                &json.replace("\"rows\":[]", "\"extra\":1,\"rows\":[]")
            )
            .is_err()
        );
    }
}
