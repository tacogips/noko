use noko_audit::{
    AuditCategory, DefectRow, DefectStatus, Disposition, GateEvidence, Ledgers, SourceOrigin,
    TraceRow, audit, extract_required_defect_ids, extract_required_ids, live_noko_ids,
    load_frozen_inventory,
};
use std::{
    collections::{BTreeSet, HashSet},
    fs,
    path::{Path, PathBuf},
};

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..")
}
#[test]
fn frozen_inventory_contains_voice_and_host_capabilities_without_duplicates() {
    let frozen = load_frozen_inventory(&root().join("testdata/audit")).expect("frozen");
    let ids = extract_required_ids(&root(), &frozen).expect("complete source inventory");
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
    let frozen = load_frozen_inventory(&root().join("testdata/audit")).expect("frozen");
    let rows = extract_required_ids(&root(), &frozen)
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
    let defects = extract_required_defect_ids(&root())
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
    let complete = audit(&root(), &frozen, &ledger, &gates).expect("audit complete ledger");
    assert!(complete.ready);
    assert!(complete.missing_ids.is_empty());
    for missing in ["cli:voice devices", "hostweb:machine-apikey-graphql"] {
        let mut copy = ledger.clone();
        copy.rows.retain(|row| row.id != missing);
        let report = audit(&root(), &frozen, &copy, &gates).expect("audit incomplete ledger");
        assert!(!report.ready);
        assert_eq!(report.missing_ids, [missing]);
    }
}

fn seed_diff(
    expected: &BTreeSet<String>,
    candidate: &BTreeSet<String>,
) -> (Vec<String>, Vec<String>) {
    (
        expected.difference(candidate).cloned().collect(),
        candidate.difference(expected).cloned().collect(),
    )
}
fn set(values: &[&str]) -> BTreeSet<String> {
    values.iter().map(|s| (*s).to_owned()).collect()
}
#[test]
fn frozen_seed_check_accepts_intact_seed() {
    assert_eq!(
        seed_diff(&set(&["cli:a"]), &set(&["cli:a"])),
        (vec![], vec![])
    );
}
#[test]
fn frozen_seed_check_rejects_one_omitted_cli_id() {
    let expected = set(&["cli:a", "cli:b", "unit:x"]);
    let live = set(&["unit:x"]);
    let remaining = expected.difference(&live).cloned().collect();
    assert_eq!(
        seed_diff(&remaining, &set(&["cli:a"])),
        (vec!["cli:b".to_string()], vec![])
    );
}
#[test]
fn frozen_seed_check_rejects_extra_id() {
    assert_eq!(
        seed_diff(&set(&["cli:a"]), &set(&["cli:a", "cli:z"])),
        (vec![], vec!["cli:z".to_string()])
    );
}
fn read_toml(path: &Path) -> toml::Value {
    toml::from_str(&fs::read_to_string(path).unwrap_or_else(|e| panic!("{}: {e}", path.display())))
        .expect("TOML")
}
#[test]
#[ignore]
fn frozen_inventory_equals_baseline_seed() {
    let baseline = PathBuf::from(
        std::env::var_os("NOKO_AUDIT_SEED_BASELINE").expect("NOKO_AUDIT_SEED_BASELINE"),
    );
    let audit = baseline.join("testdata/audit");
    let index = read_toml(&audit.join("traceability.toml"));
    let includes: BTreeSet<_> = index["include"]
        .as_array()
        .expect("include")
        .iter()
        .map(|v| v.as_str().unwrap().to_owned())
        .collect();
    let fragments: BTreeSet<_> = fs::read_dir(audit.join("traceability"))
        .expect("fragments")
        .map(|e| e.expect("entry").path())
        .filter(|p| p.extension().is_some_and(|e| e == "toml"))
        .map(|p| format!("traceability/{}", p.file_name().unwrap().to_str().unwrap()))
        .collect();
    assert_eq!(includes, fragments);
    let mut rows = BTreeSet::new();
    for include in includes {
        let fragment = read_toml(&audit.join(include));
        for row in fragment["row"].as_array().expect("rows") {
            rows.insert(row["id"].as_str().unwrap().to_owned());
        }
    }
    let surface: BTreeSet<_> = rows
        .iter()
        .filter(|id| id.starts_with("cli:"))
        .cloned()
        .collect();
    let live: BTreeSet<_> = live_noko_ids(&baseline)
        .expect("live IDs")
        .into_iter()
        .collect();
    let expected: BTreeSet<_> = rows.difference(&live).cloned().collect();
    let plugins = read_toml(&baseline.join("testdata/parity/inventory/plugins.toml"));
    let addons: BTreeSet<_> = plugins["row"]
        .as_array()
        .expect("plugins")
        .iter()
        .filter_map(|row| {
            row["id"]
                .as_str()
                .and_then(|id| id.strip_prefix("addon:"))
                .map(str::to_owned)
        })
        .collect();
    let frozen = load_frozen_inventory(&root().join("testdata/audit")).expect("frozen");
    let mut clean = true;
    for (name, expected, candidate) in [
        ("ids", expected, frozen.ids.iter().cloned().collect()),
        ("addons", addons, frozen.addons.iter().cloned().collect()),
        (
            "surface_cli",
            surface,
            frozen.surface_cli.iter().cloned().collect(),
        ),
    ] {
        let (missing, unexpected) = seed_diff(&expected, &candidate);
        println!("{name} missing_from_frozen={missing:?} unexpected_in_frozen={unexpected:?}");
        clean &= missing.is_empty() && unexpected.is_empty();
    }
    assert!(clean, "frozen inventory differs from baseline");
    extract_required_ids(&root(), &frozen).expect("mapped surface");
}
#[test]
fn required_workflow_definition_action_missing_from_docs() {
    let frozen = load_frozen_inventory(&root().join("testdata/audit")).expect("frozen");
    let temp = tempfile::tempdir().expect("temp root");
    let command = temp.path().join("design-docs/specs/command.md");
    fs::create_dir_all(command.parent().unwrap()).unwrap();
    let original = fs::read_to_string(root().join("design-docs/specs/command.md")).unwrap();
    fs::write(&command, &original).unwrap();
    extract_required_ids(temp.path(), &frozen).expect("intact docs");
    let mut count = 0;
    let changed: String = original
        .lines()
        .map(|line| {
            if line.contains("workflow definition <action>") && line.contains("Actions:") {
                assert!(line.contains(r"\|update-prompt"));
                count += 1;
                line.replace(r"\|update-prompt", "")
            } else {
                line.to_owned()
            }
        })
        .collect::<Vec<_>>()
        .join("\n");
    assert_eq!(count, 1);
    fs::write(command, changed).unwrap();
    let error = extract_required_ids(temp.path(), &frozen)
        .expect_err("missing action")
        .to_string();
    assert!(
        error.contains("cli:workflow definition update-prompt"),
        "{error}"
    );
    for other in [
        "history",
        "show",
        "diff",
        "update",
        "restore",
        "undo",
        "redo",
        "import",
        "export",
        "prune",
        "purge-history",
    ] {
        assert!(
            !error.contains(&format!("cli:workflow definition {other}\"")),
            "{error}"
        );
    }
}
