use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
};

use noko_audit::{
    all_required_covered, all_required_defects_covered, cutover_ready, has_open_blocker,
    has_pending_drift, no_duplicate_defect_ids, no_duplicate_row_ids, surface_missing,
    test_support::{SnapshotForTests, snapshot_for_tests},
    valid_defect_row, valid_trace_row, wire,
};
use serde::Deserialize;
use sha2::{Digest, Sha256};

#[derive(Deserialize)]
struct Snapshot {
    required_ids: Vec<String>,
    required_defect_ids: Vec<String>,
    rows: Vec<wire::TraceRow>,
    defects: Vec<wire::DefectRow>,
    gaps: Vec<wire::GapRow>,
    drifts: Vec<wire::DriftRow>,
    formal_clean: bool,
    archtest_clean: bool,
    supply_chain_clean: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Results {
    valid_trace_row: Vec<bool>,
    valid_defect_row: Vec<bool>,
    no_duplicate_row_ids: bool,
    all_required_covered: bool,
    no_duplicate_defect_ids: bool,
    all_required_defects_covered: bool,
    has_open_blocker: bool,
    has_pending_drift: bool,
    cutover_ready: bool,
    surface_missing: Vec<String>,
}

#[derive(Deserialize)]
struct Vector {
    name: String,
    snapshot: Snapshot,
    upstream: Vec<String>,
    got: Vec<String>,
    excluded: Vec<String>,
    renames: BTreeMap<String, String>,
    results: Results,
}

#[test]
fn replay_lean_vectors() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let path = root.join("testdata/audit/lean-vectors.jsonl");
    let digest = fs::read_to_string(root.join("testdata/audit/lean-vectors.sha256"))
        .expect("read vector checksum");
    let bytes = fs::read(&path).expect("read vector bytes");
    let actual: String = Sha256::digest(&bytes)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    assert_eq!(
        Some(actual.as_str()),
        digest.split_whitespace().next(),
        "vector digest"
    );
    let text = fs::read_to_string(&path).expect("read vectors");
    let mut names = BTreeSet::new();
    let mut count = 0;
    for line in text.lines() {
        let vector: Vector = serde_json::from_str(line).expect("decode Lean vector");
        count += 1;
        names.insert(vector.name.clone());
        let s = vector.snapshot;
        let rows: Vec<_> = s.rows.into_iter().map(Into::into).collect();
        let defects: Vec<_> = s.defects.into_iter().map(Into::into).collect();
        let gaps: Vec<_> = s.gaps.into_iter().map(Into::into).collect();
        let drifts: Vec<_> = s.drifts.into_iter().map(Into::into).collect();
        let r = vector.results;
        let name = &vector.name;
        assert_eq!(
            rows.iter().map(valid_trace_row).collect::<Vec<_>>(),
            r.valid_trace_row,
            "{name}: validTraceRow"
        );
        assert_eq!(
            defects.iter().map(valid_defect_row).collect::<Vec<_>>(),
            r.valid_defect_row,
            "{name}: validDefectRow"
        );
        assert_eq!(
            no_duplicate_row_ids(&rows),
            r.no_duplicate_row_ids,
            "{name}: noDuplicateRowIds"
        );
        assert_eq!(
            all_required_covered(&s.required_ids, &rows),
            r.all_required_covered,
            "{name}: allRequiredCovered"
        );
        assert_eq!(
            no_duplicate_defect_ids(&defects),
            r.no_duplicate_defect_ids,
            "{name}: noDuplicateDefectIds"
        );
        assert_eq!(
            all_required_defects_covered(&s.required_defect_ids, &defects),
            r.all_required_defects_covered,
            "{name}: allRequiredDefectsCovered"
        );
        assert_eq!(
            has_open_blocker(&gaps),
            r.has_open_blocker,
            "{name}: hasOpenBlocker"
        );
        assert_eq!(
            has_pending_drift(&drifts),
            r.has_pending_drift,
            "{name}: hasPendingDrift"
        );
        let rename = |id: &str| {
            vector
                .renames
                .get(id)
                .cloned()
                .unwrap_or_else(|| id.to_owned())
        };
        assert_eq!(
            surface_missing(&vector.upstream, &vector.got, &rename, &vector.excluded),
            r.surface_missing,
            "{name}: surfaceMissing"
        );
        let snapshot = snapshot_for_tests(SnapshotForTests {
            required_ids: s.required_ids,
            required_defect_ids: s.required_defect_ids,
            rows,
            defects,
            gaps,
            drifts,
            formal_clean: s.formal_clean,
            archtest_clean: s.archtest_clean,
            supply_chain_clean: s.supply_chain_clean,
        });
        assert_eq!(
            cutover_ready(&snapshot),
            r.cutover_ready,
            "{name}: cutoverReady"
        );
    }
    assert!(count >= 512, "expected at least 512 vectors, got {count}");
    let manifest: toml::Value = include_str!("../../../../testdata/audit/theorems.toml")
        .parse()
        .expect("theorem manifest");
    for theorem in manifest.as_table().expect("theorem table").keys() {
        assert!(
            names.iter().any(|name| name == theorem
                || name
                    .strip_prefix(theorem)
                    .is_some_and(|suffix| suffix.starts_with(':'))),
            "missing boundary vector for {theorem}"
        );
    }
}
