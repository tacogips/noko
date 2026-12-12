mod support;

use noko_audit::{
    Disposition, DriftStatus, GapSeverity, GapStatus, extract_required_defect_ids,
    load_frozen_inventory,
};
use std::fs;
use support::Fixture;

fn remove_row(f: &Fixture, id: &str) {
    let path = f.fragment(id);
    f.edit(&path, "row", |rows| {
        let before = rows.len();
        rows.retain(|r| r["id"].as_str() != Some(id));
        assert_eq!(before - rows.len(), 1);
    });
}
fn remove_defect(f: &Fixture, id: &str) {
    f.edit("defects.toml", "defect", |rows| {
        let before = rows.len();
        rows.retain(|r| r["id"].as_str() != Some(id));
        assert_eq!(before - rows.len(), 1);
    });
}
#[test]
fn baseline_matches_committed_registers() {
    let f = Fixture::new();
    let ledger = f.ledgers();
    let report = f.report();
    assert!(report.missing_ids.is_empty(), "{:?}", report.missing_ids);
    assert!(
        report.missing_defect_ids.is_empty(),
        "{:?}",
        report.missing_defect_ids
    );
    assert!(report.duplicate_row_ids.is_empty());
    assert!(report.duplicate_defect_ids.is_empty());
    assert!(report.invalid_row_ids.is_empty());
    assert!(report.invalid_defect_ids.is_empty());
    assert!(
        report.unverified_target_ids.is_empty(),
        "{:?}",
        report.unverified_target_ids
    );
    assert!(
        report.unverified_plan_ids.is_empty(),
        "{:?}",
        report.unverified_plan_ids
    );
    assert!(report.unverified_test_ids.is_empty());
    assert!(report.invalid_waiver_ids.is_empty());
    assert!(report.failed_gates.is_empty());
    let mut blockers: Vec<_> = ledger
        .gaps
        .iter()
        .filter(|g| g.severity == GapSeverity::Blocker && g.status == GapStatus::Open)
        .map(|g| g.id.clone())
        .collect();
    blockers.sort();
    blockers.dedup();
    let mut drift: Vec<_> = ledger
        .drifts
        .iter()
        .filter(|d| d.status == DriftStatus::Pending)
        .map(|d| d.tree.clone())
        .collect();
    drift.sort();
    drift.dedup();
    assert_eq!(report.open_blocker_ids, blockers);
    assert_eq!(report.pending_drift_trees, drift);
    assert_eq!(report.ready, blockers.is_empty() && drift.is_empty());
}
#[test]
fn missing_voice_devices() {
    let f = Fixture::new();
    remove_row(&f, "cli:voice devices");
    let r = f.report();
    assert!(!r.ready);
    assert_eq!(r.missing_ids, ["cli:voice devices"]);
}
#[test]
fn missing_machine_apikey() {
    let f = Fixture::new();
    remove_row(&f, "hostweb:machine-apikey-graphql");
    let r = f.report();
    assert!(!r.ready);
    assert_eq!(r.missing_ids, ["hostweb:machine-apikey-graphql"]);
}
#[test]
fn duplicate_row_across_fragments() {
    let f = Fixture::new();
    let id = "hostweb:machine-apikey-graphql";
    let source = f.fragment(id);
    let value: toml::Value =
        toml::from_str(&fs::read_to_string(f.dir.path().join(&source)).expect("fragment"))
            .expect("TOML");
    let row = value["row"]
        .as_array()
        .expect("rows")
        .iter()
        .find(|r| r["id"].as_str() == Some(id))
        .expect("row")
        .clone();
    let other = if source != "traceability/web-desktop.toml" {
        "traceability/web-desktop.toml"
    } else {
        "traceability/cli.toml"
    };
    f.edit(other, "row", |rows| rows.push(row));
    let r = f.report();
    assert!(!r.ready);
    assert_eq!(r.duplicate_row_ids, [id]);
}
#[test]
fn missing_p2() {
    let f = Fixture::new();
    remove_defect(&f, "P2");
    let r = f.report();
    assert!(!r.ready);
    assert_eq!(r.missing_defect_ids, ["P2"]);
}
#[test]
fn missing_wave2_defect_still_required() {
    let f = Fixture::new();
    let id = "W2-D21-08";
    assert!(
        extract_required_defect_ids(&f.root)
            .expect("defect inventory")
            .iter()
            .any(|v| v == id)
    );
    remove_defect(&f, id);
    let r = f.report();
    assert!(!r.ready);
    assert_eq!(r.missing_defect_ids, [id]);
}
#[test]
fn duplicate_defect() {
    let f = Fixture::new();
    f.edit("defects.toml", "defect", |rows| {
        let row = rows
            .iter()
            .find(|r| r["id"].as_str() == Some("W2-D21-08"))
            .expect("W2-D21-08")
            .clone();
        rows.push(row);
    });
    let r = f.report();
    assert!(!r.ready);
    assert_eq!(r.duplicate_defect_ids, ["W2-D21-08"]);
}
#[test]
fn invalid_waiver() {
    let f = Fixture::new();
    f.edit("defects.toml", "defect", |rows| {
        let row = rows
            .iter_mut()
            .find(|r| r["id"].as_str() == Some("W2-D21-08"))
            .expect("W2-D21-08");
        row["status"] = "waived_by_owner".into();
        row["remediation_ref"] = "D99999999".into();
    });
    let r = f.report();
    assert!(!r.ready);
    assert_eq!(r.invalid_waiver_ids, ["W2-D21-08"]);
}
#[test]
fn added_open_blocker() {
    let f = Fixture::new();
    let mut expected = f.report().open_blocker_ids;
    f.edit("gaps.toml", "gap", |rows| {
        rows.push(
            toml::from_str("id = 'GAP-TEST-NEGATIVE'\nseverity = 'blocker'\nstatus = 'open'\n")
                .expect("gap"),
        )
    });
    expected.push("GAP-TEST-NEGATIVE".into());
    expected.sort();
    let r = f.report();
    assert!(!r.ready);
    assert_eq!(r.open_blocker_ids, expected);
}
#[test]
fn pending_drift() {
    let f = Fixture::new();
    let mut expected = f.report().pending_drift_trees;
    f.edit("drift.toml", "drift", |rows| {
        rows.push(
            toml::from_str("tree = 'negative-test-tree'\nstatus = 'pending'\n").expect("drift"),
        )
    });
    expected.push("negative-test-tree".into());
    expected.sort();
    let r = f.report();
    assert!(!r.ready);
    assert_eq!(r.pending_drift_trees, expected);
}
#[test]
fn missing_and_failed_gate_logs() {
    let f = Fixture::new();
    for (gate, report_name) in [
        ("formal", "formal"),
        ("archtest", "archtest"),
        ("supply-chain", "supply_chain"),
    ] {
        let path = f.dir.path().join(format!("{gate}.log"));
        for contents in [None, Some("synthetic gate\nREVISION=abc\nEXIT_STATUS=1\n")] {
            if let Some(text) = contents {
                fs::write(&path, text).expect("failed log");
            } else {
                fs::remove_file(&path).expect("remove log");
            }
            let r = f.cli_report();
            assert_eq!(r["ready"], false);
            assert_eq!(r["failed_gates"], serde_json::json!([report_name]));
        }
        fs::write(path, "synthetic gate\nREVISION=abc\nEXIT_STATUS=0\n").expect("clean log");
    }
}
#[test]
fn missing_frozen_inventory_is_error() {
    let f = Fixture::new();
    let missing = f.dir.path().join("frozen-inventory.toml");
    fs::remove_file(&missing).expect("remove frozen inventory");
    let error = load_frozen_inventory(f.dir.path())
        .expect_err("missing frozen inventory")
        .to_string();
    assert!(error.contains(&missing.display().to_string()), "{error}");
}
#[test]
fn malformed_inventory_is_error() {
    let f = Fixture::new();
    let path = f.dir.path().join("frozen-inventory.toml");
    let original = fs::read_to_string(&path).expect("frozen inventory");
    let mut value: toml::Value = toml::from_str(&original).expect("valid TOML");
    let ids = value["ids"].as_array().expect("ids").clone();
    for (label, text) in [
        ("syntax", "not toml = [".to_owned()),
        ("duplicate", {
            let mut v = value.clone();
            v["ids"] = toml::Value::Array(vec![ids[0].clone(), ids[0].clone()]);
            toml::to_string(&v).unwrap()
        }),
        ("unsorted", {
            let mut v = value.clone();
            v["ids"] = toml::Value::Array(vec![ids[1].clone(), ids[0].clone()]);
            toml::to_string(&v).unwrap()
        }),
        ("decision", {
            let mut v = value.clone();
            v["decision"] = "OTHER".into();
            toml::to_string(&v).unwrap()
        }),
        ("surface_cli", {
            value.as_table_mut().unwrap().remove("surface_cli");
            toml::to_string(&value).unwrap()
        }),
    ] {
        fs::write(&path, text).expect("write malformed inventory");
        assert!(
            load_frozen_inventory(f.dir.path()).is_err(),
            "{label} must fail"
        );
    }
}
#[test]
fn nonexistent_ported_target() {
    let f = Fixture::new();
    let row = f
        .ledgers()
        .rows
        .into_iter()
        .find(|r| r.disposition == Disposition::Ported)
        .expect("ported row");
    let id = row.id;
    let fragment = f.fragment(&id);
    f.edit(&fragment, "row", |rows| {
        let row = rows
            .iter_mut()
            .find(|r| r["id"].as_str() == Some(&id))
            .expect("row");
        row["rust_targets"] = toml::Value::Array(vec!["nonexistent-negative-target".into()]);
    });
    let r = f.report();
    assert!(!r.ready);
    assert_eq!(r.unverified_target_ids, [id]);
}
