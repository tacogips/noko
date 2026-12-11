use noko_audit::{
    AuditCategory, DefectRow, DefectStatus, Disposition, GateEvidence, Ledgers, PinnedTrees,
    SourceOrigin, TraceRow, audit, extract_required_defect_ids, extract_required_ids,
};
use std::{collections::HashSet, fs, path::Path};

fn pinned_trees() -> PinnedTrees {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let pins = fs::read_to_string(root.join("testdata/audit/trees.json")).expect("tree pins");
    let mut trees: PinnedTrees = serde_json::from_str(&pins).expect("valid tree pins");
    trees
        .resolve_tree_roots(Some(
            &root.join("../vemna").canonicalize().expect("upstream root"),
        ))
        .expect("resolve pins");
    trees.noko = root;
    trees
}

#[test]
fn pinned_inventory_contains_voice_and_host_capabilities_without_duplicates() {
    let ids = extract_required_ids(
        &pinned_trees(),
        &std::env::var_os("PATH").unwrap_or_default(),
    )
    .expect("complete source inventory");
    for id in [
        "cli:voice listen",
        "cli:voice devices",
        "hostweb:loopback-listener",
        "hostweb:browser-csrf-profile-auth",
        "hostweb:machine-apikey-graphql",
        "hostweb:config-graphql-chain",
        "hostweb:api-v1-routes",
        "hostweb:webview-asset-handler",
    ] {
        assert!(ids.iter().any(|found| found == id), "missing {id}");
    }
    assert_eq!(ids.len(), ids.iter().collect::<HashSet<_>>().len());
}

#[test]
fn audit_detects_removed_voice_and_host_rows_in_synthetic_ledger() {
    let trees = pinned_trees();
    let rows = extract_required_ids(&trees, &std::env::var_os("PATH").unwrap_or_default())
        .expect("complete source inventory")
        .into_iter()
        .map(|id| TraceRow {
            id,
            origin: SourceOrigin::Both,
            category: AuditCategory::Subsystem,
            disposition: Disposition::Ported,
            exclusion_reason: None,
            rust_targets: vec!["synthetic target".into()],
            plan_ref: Some("synthetic plan".into()),
            test_evidence: vec!["synthetic test".into()],
            lean_spec: None,
        })
        .collect();
    let defects =
        extract_required_defect_ids(&trees, &std::env::var_os("PATH").unwrap_or_default())
            .expect("complete defect inventory")
            .into_iter()
            .map(|id| DefectRow {
                id,
                upstream_ref: "synthetic upstream".into(),
                status: DefectStatus::Remediated,
                remediation_ref: "synthetic remediation".into(),
                verifier_ref: "synthetic verifier".into(),
            })
            .collect();
    let ledger = Ledgers {
        rows,
        defects,
        ..Ledgers::default()
    };
    let gates = GateEvidence {
        formal_clean: true,
        archtest_clean: true,
        supply_chain_clean: true,
    };
    let complete = audit(
        &trees,
        &ledger,
        &gates,
        &std::env::var_os("PATH").unwrap_or_default(),
    )
    .expect("audit complete ledger");
    assert!(complete.ready);
    assert!(complete.missing_ids.is_empty());
    for missing in ["cli:voice devices", "hostweb:machine-apikey-graphql"] {
        let mut copy = ledger.clone();
        copy.rows.retain(|row| row.id != missing);
        let report = audit(
            &trees,
            &copy,
            &gates,
            &std::env::var_os("PATH").unwrap_or_default(),
        )
        .expect("audit incomplete ledger");
        assert!(!report.ready);
        assert_eq!(report.missing_ids, [missing]);
    }
}
