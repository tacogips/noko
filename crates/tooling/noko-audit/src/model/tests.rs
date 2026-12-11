use super::*;
fn row() -> TraceRow {
    TraceRow {
        id: "x".into(),
        origin: SourceOrigin::Both,
        category: AuditCategory::Subsystem,
        disposition: Disposition::Ported,
        exclusion_reason: None,
        rust_targets: vec!["x".into()],
        plan_ref: Some("x".into()),
        test_evidence: vec!["x".into()],
        lean_spec: None,
    }
}
fn defect() -> DefectRow {
    DefectRow {
        id: "d".into(),
        upstream_ref: "u".into(),
        status: DefectStatus::Remediated,
        remediation_ref: "r".into(),
        verifier_ref: "v".into(),
    }
}
fn snapshot() -> AuditSnapshot {
    AuditSnapshot {
        required_ids: vec!["x".into()],
        required_defect_ids: vec!["d".into()],
        rows: vec![row()],
        defects: vec![defect()],
        gaps: vec![],
        drifts: vec![],
        formal_clean: true,
        archtest_clean: true,
        supply_chain_clean: true,
    }
}
#[test]
fn valid_rows_follow_lean_option_and_list_rules() {
    let mut r = row();
    assert!(valid_trace_row(&r));
    r.id.clear();
    assert!(!valid_trace_row(&r));
    r.id = "x".into();
    r.rust_targets.clear();
    assert!(!valid_trace_row(&r));
    r.rust_targets.push("".into());
    r.plan_ref = None;
    assert!(!valid_trace_row(&r));
    r.plan_ref = Some(String::new());
    r.test_evidence.clear();
    assert!(!valid_trace_row(&r));
    r.test_evidence.push(String::new());
    assert!(valid_trace_row(&r));
    for disposition in [
        Disposition::Ported,
        Disposition::Replaced,
        Disposition::Remediated,
    ] {
        r.disposition = disposition;
        assert!(valid_trace_row(&r));
    }
    r.disposition = Disposition::Excluded;
    assert!(!valid_trace_row(&r));
    for reason in [
        ExclusionReason::Kaiba,
        ExclusionReason::Monja,
        ExclusionReason::CShim,
        ExclusionReason::TauriWailsWebView,
        ExclusionReason::DeadAppKit,
        ExclusionReason::DeprecatedAlias,
        ExclusionReason::AppleStandaloneOnlyD16,
        ExclusionReason::DeadGraphqlStub,
        ExclusionReason::SupersededD25,
        ExclusionReason::DeferredPhase8,
    ] {
        r.exclusion_reason = Some(reason);
        assert!(valid_trace_row(&r), "{reason:?}");
    }
    for disposition in [
        Disposition::Ported,
        Disposition::Replaced,
        Disposition::Remediated,
    ] {
        r.disposition = disposition;
        for reason in [
            ExclusionReason::SupersededD25,
            ExclusionReason::DeferredPhase8,
        ] {
            r.exclusion_reason = Some(reason);
            assert!(!valid_trace_row(&r), "{disposition:?}: {reason:?}");
        }
    }
}
#[test]
fn defect_requires_all_four_nonempty_strings_even_for_waiver() {
    let d = defect();
    assert!(valid_defect_row(&d));
    for i in 0..4 {
        let mut x = d.clone();
        x.status = DefectStatus::WaivedByOwner;
        match i {
            0 => x.id.clear(),
            1 => x.upstream_ref.clear(),
            2 => x.remediation_ref.clear(),
            _ => x.verifier_ref.clear(),
        };
        assert!(!valid_defect_row(&x));
    }
}
#[test]
fn omissions_duplicates_and_invalid_defects_block_cutover() {
    let s = snapshot();
    assert!(cutover_ready(&s));
    assert_eq!(count_rows_for(&s.rows, "x"), 1);
    assert_eq!(count_defects_for(&s.defects, "d"), 1);
    let mut t = s.clone();
    t.rows.clear();
    assert!(!cutover_ready(&t));
    assert!(!all_required_covered(&t.required_ids, &t.rows));
    let mut t = s.clone();
    t.rows.push(row());
    assert!(!no_duplicate_row_ids(&t.rows));
    assert!(!cutover_ready(&t));
    let mut t = s.clone();
    t.defects.clear();
    assert!(!all_required_defects_covered(
        &t.required_defect_ids,
        &t.defects
    ));
    assert!(!cutover_ready(&t));
    let mut t = s.clone();
    t.defects.push(defect());
    assert!(!no_duplicate_defect_ids(&t.defects));
    assert!(!cutover_ready(&t));
    let mut t = s.clone();
    let mut d = defect();
    d.id = "extra".into();
    d.verifier_ref.clear();
    t.defects.push(d);
    assert!(!cutover_ready(&t));
}
#[test]
fn blockers_drift_and_each_gate_block_cutover() {
    let s = snapshot();
    let mut t = s.clone();
    t.gaps.push(GapRow {
        id: "g".into(),
        severity: GapSeverity::Blocker,
        status: GapStatus::Open,
    });
    assert!(has_open_blocker(&t.gaps));
    assert!(!cutover_ready(&t));
    t.gaps[0].status = GapStatus::Fixed;
    assert!(cutover_ready(&t));
    let mut t = s.clone();
    t.drifts.push(DriftRow {
        tree: "t".into(),
        status: DriftStatus::Pending,
    });
    assert!(has_pending_drift(&t.drifts));
    assert!(!cutover_ready(&t));
    t.drifts[0].status = DriftStatus::Ignored;
    assert!(cutover_ready(&t));
    for i in 0..3 {
        let mut t = s.clone();
        match i {
            0 => t.formal_clean = false,
            1 => t.archtest_clean = false,
            _ => t.supply_chain_clean = false,
        };
        assert!(!cutover_ready(&t));
    }
}
#[test]
fn surface_diff_preserves_order_and_duplicates() {
    let up = vec!["a".into(), "b".into(), "b".into(), "c".into()];
    let got = vec!["A".into()];
    let excluded = vec!["c".into()];
    assert_eq!(
        surface_missing(&up, &got, &str::to_uppercase, &excluded),
        vec!["b", "b"]
    );
}
