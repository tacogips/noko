use noko_parity::{
    Baseline, Difference, InventoryRow,
    coverage::{CoverageInput, check},
    report::MatrixReport,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::PathBuf,
};

type Observed = BTreeMap<String, (String, String, String)>;
type Fixtures = (
    BTreeSet<String>,
    Vec<InventoryRow>,
    Vec<Difference>,
    Baseline,
    Observed,
);

#[test]
fn known_mapping_targets_do_not_require_rows() {
    let (required, mut rows, diffs, baseline, observed) = fixtures();
    let known = BTreeSet::from(["crate:noko-example".to_owned(), "crate:unused".to_owned()]);
    rows[0].noko.manifest_ref = Some("crate:noko-example".to_owned());
    let errors = check(&CoverageInput {
        required: &required,
        known: &known,
        rows: &rows,
        differences: &diffs,
        baseline: &baseline,
        observed: &observed,
        run: None,
    });
    assert!(errors.is_empty(), "{errors:?}");
    rows[0].noko.manifest_ref = Some("crate:unknown".to_owned());
    let errors = check(&CoverageInput {
        required: &required,
        known: &known,
        rows: &rows,
        differences: &diffs,
        baseline: &baseline,
        observed: &observed,
        run: None,
    });
    assert!(
        errors
            .iter()
            .any(|error| error.contains("unknown reference crate:unknown"))
    );
}

fn fixtures() -> Fixtures {
    let digest = "a".repeat(64);
    let product = format!(
        "version='1'\nsource_rev='rev'\ninventory_rev='inv'\nbinary_path='binary'\nsha256='{digest}'\nplatform='test'\n"
    );
    let baseline: Baseline = toml::from_str(&format!("toolchain='test'\nfixture_tree='test'\n[noko]\nname='noko'\n{product}\n[riela]\nname='riela'\n{product}")).unwrap();
    let row: InventoryRow = toml::from_str("id='row'\nkind='feature'\nplatforms=['test']\nscenarios=['case']\ncomparison='equivalent'\nwave='now'\n[upstream]\naudit_id='cli:test'\nentry='test'\n[noko]\nentry='test'").unwrap();
    let diff: Difference = toml::from_str("id='DIFF-0001'\ncase_ids=['case']\nclass='impl11-deferred'\ndecision_ref='doc'\norigin='test'\nreason='test'\ntest='case'\n[expected_noko]\nexit=0\nerror_class='none'\nstdout_contract='ok'").unwrap();
    let observed = ["noko", "riela"]
        .into_iter()
        .map(|n| (n.to_owned(), ("rev".into(), "inv".into(), digest.clone())))
        .collect();
    (
        BTreeSet::from(["cli:test".into()]),
        vec![row],
        vec![diff],
        baseline,
        observed,
    )
}

#[test]
fn difference_comparison_requires_an_assigned_case() {
    let (required, mut rows, diffs, baseline, observed) = fixtures();
    let evaluate = |rows: &[InventoryRow]| {
        check(&CoverageInput {
            required: &required,
            known: &BTreeSet::new(),
            rows,
            differences: &diffs,
            baseline: &baseline,
            observed: &observed,
            run: None,
        })
    };
    rows[0].comparison = toml::from_str("value = 'difference'")
        .map(
            |value: std::collections::BTreeMap<String, noko_parity::Comparison>| {
                value["value"].clone()
            },
        )
        .unwrap();
    assert!(
        evaluate(&rows)
            .iter()
            .any(|e| e.contains("lacks an assigned difference case"))
    );
    rows[0].difference = Some(noko_parity::DifferenceId("DIFF-0001".into()));
    assert!(evaluate(&rows).is_empty());
    rows[0].scenarios[0].0 = "other-case".into();
    assert!(
        evaluate(&rows)
            .iter()
            .any(|e| e.contains("lacks an assigned difference case"))
    );
}

#[test]
fn rejects_missing_duplicate_orphan_difference_deferred_and_stale() {
    let (required, rows, diffs, baseline, observed) = fixtures();
    let evaluate = |r: &[InventoryRow],
                    d: &[Difference],
                    b: &Baseline,
                    o: &BTreeMap<String, (String, String, String)>| {
        check(&CoverageInput {
            required: &required,
            known: &BTreeSet::new(),
            rows: r,
            differences: d,
            baseline: b,
            observed: o,
            run: None,
        })
    };
    assert!(evaluate(&rows, &diffs, &baseline, &observed).is_empty());
    assert!(
        evaluate(&[], &diffs, &baseline, &observed)
            .iter()
            .any(|e| e.contains("missing row"))
    );
    assert!(
        evaluate(
            &[rows[0].clone(), rows[0].clone()],
            &diffs,
            &baseline,
            &observed
        )
        .iter()
        .any(|e| e.contains("duplicate row"))
    );
    let mut row = rows[0].clone();
    row.noko.entry = "UNREVIEWED".into();
    assert!(
        evaluate(&[row], &diffs, &baseline, &observed)
            .iter()
            .any(|e| e.contains("unreviewed mapping"))
    );
    let mut row = rows[0].clone();
    row.platforms.clear();
    assert!(
        evaluate(&[row], &diffs, &baseline, &observed)
            .iter()
            .any(|e| e.contains("no platforms"))
    );
    let mut row = rows[0].clone();
    row.noko.manifest_ref = Some("plugin:stale".into());
    assert!(
        evaluate(&[row], &diffs, &baseline, &observed)
            .iter()
            .any(|e| e.contains("unknown reference"))
    );
    let mut diff = diffs[0].clone();
    diff.test.0 = "unassigned".into();
    assert!(
        evaluate(&rows, &[diff], &baseline, &observed)
            .iter()
            .any(|e| e.contains("test is not assigned"))
    );
    let mut row = rows[0].clone();
    row.upstream.audit_id = Some("cli:orphan".into());
    assert!(
        evaluate(&[row], &diffs, &baseline, &observed)
            .iter()
            .any(|e| e.contains("orphan row"))
    );
    let mut row = rows[0].clone();
    row.difference = Some(noko_parity::DifferenceId("missing".into()));
    assert!(
        evaluate(&[row], &diffs, &baseline, &observed)
            .iter()
            .any(|e| e.contains("missing difference"))
    );
    for field in ["decision", "test"] {
        let mut diff = diffs[0].clone();
        if field == "decision" {
            diff.decision_ref.clear();
        } else {
            diff.test.0.clear();
        }
        assert!(
            evaluate(&rows, &[diff], &baseline, &observed)
                .iter()
                .any(|e| e.contains("lacks decision_ref or test"))
        );
    }
    let mut row = rows[0].clone();
    row.comparison = noko_parity::Comparison::Deferred;
    assert!(
        evaluate(&[row], &diffs, &baseline, &observed)
            .iter()
            .any(|e| e.contains("deferred without"))
    );
    for index in 0..3 {
        let mut actual = observed.clone();
        let pin = actual.get_mut("noko").unwrap();
        match index {
            0 => pin.0.clear(),
            1 => pin.1.clear(),
            _ => pin.2.clear(),
        };
        assert!(
            evaluate(&rows, &diffs, &baseline, &actual)
                .iter()
                .any(|e| e.contains("stale baseline"))
        );
    }
}

#[test]
fn rejects_missing_and_bad_run_evidence() {
    let (required, rows, diffs, baseline, observed) = fixtures();
    let dir: PathBuf = std::env::temp_dir().join(format!("noko-coverage-{}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    let empty = MatrixReport { cases: vec![] };
    let errors = check(&CoverageInput {
        required: &required,
        known: &BTreeSet::new(),
        rows: &rows,
        differences: &diffs,
        baseline: &baseline,
        observed: &observed,
        run: Some((&empty, &dir)),
    });
    assert!(errors.iter().any(|e| e.contains("missing evidence")));
    assert!(
        errors
            .iter()
            .any(|e| e.contains("difference DIFF-0001 test not executed"))
    );
    let digest = "a".repeat(64);
    let make = |status: &str| -> MatrixReport {
        serde_json::from_str(&format!(r#"{{"cases":[{{"case":"case","platform":"test","revisions":{{"riela":{{"revision":"rev","sha256":"{digest}"}},"noko":{{"revision":"rev","sha256":"{digest}"}}}},"verdict":{status},"evidence_paths":{{"riela":"riela.json","noko":"noko.json"}}}}]}}"#)).unwrap()
    };
    for product in ["riela", "noko"] {
        let value = serde_json::json!({"case_id":"case", "product":product, "binary_sha256":digest, "steps":[{"exit":0,"stdout":"","stderr":"","events":[],"api_responses":[],"fs_snapshot":{},"mock_trace":[],"exec_log":[],"egress_log":[]}]});
        fs::write(dir.join(format!("{product}.json")), value.to_string()).unwrap();
    }
    let valid = make(r#"{"status":"pass"}"#);
    assert!(
        check(&CoverageInput {
            required: &required,
            known: &BTreeSet::new(),
            rows: &rows,
            differences: &diffs,
            baseline: &baseline,
            observed: &observed,
            run: Some((&valid, &dir))
        })
        .is_empty()
    );
    fs::write(dir.join("noko.json"), "{}").unwrap();
    assert!(
        check(&CoverageInput {
            required: &required,
            known: &BTreeSet::new(),
            rows: &rows,
            differences: &diffs,
            baseline: &baseline,
            observed: &observed,
            run: Some((&valid, &dir))
        })
        .iter()
        .any(|e| e.contains("invalid evidence"))
    );
    for status in [
        r#"{"status":"mismatch","field":"x","riela":0,"noko":1}"#,
        r#"{"status":"inconclusive","reason":"x"}"#,
    ] {
        let matrix = make(status);
        let errors = check(&CoverageInput {
            required: &required,
            known: &BTreeSet::new(),
            rows: &rows,
            differences: &diffs,
            baseline: &baseline,
            observed: &observed,
            run: Some((&matrix, &dir)),
        });
        assert!(errors.iter().any(|e| e.contains("failing verdict")));
    }
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn addon_catalog_reconciliation_fails_closed() {
    use noko_parity::inventory::riela_addons::{EXCLUDED, parse, reconcile_d20};
    let mut source = String::from("public enum RielaBuiltinAddonCatalog {\n");
    let mut data = String::from("pub const BUILTIN_WORKFLOW_IDS: [&str; 71] = [\n");
    for i in 0..66 {
        source.push_str(&format!(
            ".init(name: \"riela/builtin-{i}\", version: \"1\"),\n"
        ));
        data.push_str(&format!("\"noko/builtin-{i}\",\n"));
    }
    data.push_str("\"noko/kiro-sdk-worker\",\"noko/muse-sdk-worker\",\"noko/opencode-sdk-worker\",\"noko/pi-sdk-worker\",\"noko/typesafe-decision\",];\nconst RETAINED: [(&str, OfficialBinding); 29] = [\n");
    for i in 0..29 {
        source.push_str(&format!(
            ".init(name: \"riela/external-{i}\", version: \"1\"),\n"
        ));
        data.push_str(&format!("(\"external-{i}\", binding(\"noko/test\")),\n"));
    }
    for name in EXCLUDED {
        source.push_str(&format!(".init(name: \"{name}\", version: \"1\"),\n"));
    }
    source.push('}');
    data.push_str("];");
    let names = parse(&source).unwrap();
    let (builtins, external) = reconcile_d20(&names, &data).unwrap();
    assert_eq!((builtins.len(), external.len()), (66, 29));
    assert!(reconcile_d20(&names, &data.replace("external-28", "missing")).is_err());
    let mut deferred = names.clone();
    deferred.insert("kaiba/future-native-store".into());
    assert!(reconcile_d20(&deferred, &data).is_ok());
    let mut unknown = names.clone();
    unknown.insert("riela/unclassified".into());
    let error = reconcile_d20(&unknown, &data).unwrap_err().to_string();
    assert!(error.contains("no recorded disposition") && error.contains("riela/unclassified"));
    assert!(parse("public enum RielaBuiltinAddonCatalog { .init(name: \"x\", version: \"1\"), .init(name: \"x\", version: \"1\") }").is_err());
}

#[test]
fn kaiba_addons_require_the_architect_deferral() {
    use noko_parity::{Comparison, inventory::riela_addons::kaiba_deferral_error};

    let (required, rows, diffs, baseline, observed) = fixtures();
    let mut row = rows[0].clone();
    row.id.0 = "addon:kaiba/future-native-store".into();
    row.comparison = Comparison::Deferred;
    row.difference = Some(noko_parity::DifferenceId("DIFF-0056".into()));
    assert!(kaiba_deferral_error(&row).is_none());

    row.comparison = Comparison::Equivalent;
    assert!(kaiba_deferral_error(&row).is_some());
    row.comparison = Comparison::Deferred;
    row.difference = None;
    assert!(kaiba_deferral_error(&row).is_some());
    row.difference = Some(noko_parity::DifferenceId("DIFF-0001".into()));
    assert!(kaiba_deferral_error(&row).is_some());
    let errors = check(&CoverageInput {
        required: &required,
        known: &BTreeSet::new(),
        rows: &[row.clone()],
        differences: &diffs,
        baseline: &baseline,
        observed: &observed,
        run: None,
    });
    assert!(
        errors
            .iter()
            .any(|error| error.contains("must defer Kaiba with DIFF-0056"))
    );

    row.id.0 = "addon:riela/other".into();
    assert!(kaiba_deferral_error(&row).is_none());
}

#[test]
fn checked_in_inventory_covers_independent_required_ids() {
    #[derive(serde::Deserialize)]
    struct Ledger {
        row: Vec<InventoryRow>,
    }
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let path = std::env::var_os("PATH").unwrap_or_default();
    let required = noko_parity::inventory::required_ids(
        &root,
        &root.join("testdata/audit/trees.json"),
        Some(&root.join("../vemna").canonicalize().unwrap()),
        &path,
    )
    .expect("independent inventory must reconcile");
    let mut covered = BTreeSet::new();
    for file in ["features.toml", "plugins.toml"] {
        let text = fs::read_to_string(root.join("testdata/parity/inventory").join(file)).unwrap();
        let ledger: Ledger = toml::from_str(&text).unwrap();
        for row in ledger.row {
            if let Some(id) = row.upstream.audit_id {
                covered.insert(id);
            }
            if let Some(id) = row.noko.surface_op_id {
                covered.insert(format!("surface:{id}"));
            }
            if let Some(id) = row.noko.manifest_ref {
                covered.insert(id);
            }
            if required.contains(&row.id.0) {
                covered.insert(row.id.0);
            }
        }
    }
    let known = noko_parity::inventory::known_ids(&root).expect("known mappings must reconcile");
    let missing: BTreeSet<_> = required.difference(&covered).collect();
    let unknown: BTreeSet<_> = covered
        .difference(&required)
        .filter(|id| !known.contains(*id))
        .collect();
    assert!(
        missing.is_empty(),
        "inventory is missing required IDs: {missing:?}"
    );
    assert!(
        unknown.is_empty(),
        "inventory has unknown references: {unknown:?}"
    );
}

#[test]
fn checked_in_ledgers_report_invalid_exits_and_pending_baseline_validation() {
    #[derive(serde::Deserialize)]
    struct Ledger {
        row: Vec<InventoryRow>,
    }
    #[derive(serde::Deserialize)]
    struct Differences {
        difference: Vec<Difference>,
    }

    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let path = std::env::var_os("PATH").unwrap_or_default();
    let required = noko_parity::inventory::required_ids(
        &root,
        &root.join("testdata/audit/trees.json"),
        Some(&root.join("../vemna").canonicalize().unwrap()),
        &path,
    )
    .expect("independent inventory must reconcile");
    let inventory = root.join("testdata/parity/inventory");
    let rows: Vec<InventoryRow> = ["features.toml", "plugins.toml"]
        .into_iter()
        .flat_map(|file| {
            let text = fs::read_to_string(inventory.join(file)).unwrap();
            toml::from_str::<Ledger>(&text).unwrap().row
        })
        .collect();
    let mut rows = rows;
    noko_parity::inventory::overlay::merge(&mut rows, &inventory.join("map"))
        .expect("inventory mappings must be valid");
    let mut differences: Differences =
        toml::from_str(&fs::read_to_string(root.join("testdata/parity/differences.toml")).unwrap())
            .unwrap();
    for entry in fs::read_dir(root.join("testdata/parity/differences")).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().is_some_and(|ext| ext == "toml") {
            let overlay: Differences = toml::from_str(&fs::read_to_string(path).unwrap()).unwrap();
            differences.difference.extend(overlay.difference);
        }
    }
    let baseline: Baseline =
        toml::from_str(&fs::read_to_string(root.join("testdata/parity/baseline.toml")).unwrap())
            .unwrap();
    // This test validates the ledger independently of binary provenance. The checked-in
    // Noko runs live; pinned upstream products still fail closed without observations.
    let errors = check(&CoverageInput {
        required: &required,
        known: &noko_parity::inventory::known_ids(&root).expect("known mappings must reconcile"),
        rows: &rows,
        differences: &differences.difference,
        baseline: &baseline,
        observed: &BTreeMap::new(),
        run: None,
    });
    let ledger_errors: BTreeSet<_> = errors
        .iter()
        .filter(|error| !error.starts_with("stale baseline "))
        .cloned()
        .collect();
    let expected_errors: BTreeSet<_> = differences
        .difference
        .iter()
        .filter(|difference| difference.expected_noko.exit.is_some_and(|exit| exit < 0))
        .map(|difference| {
            format!(
                "difference {} has invalid negative expected exit",
                difference.id.0
            )
        })
        .collect();
    assert!(
        expected_errors.is_empty(),
        "negative exits must not be present"
    );
    assert_eq!(
        ledger_errors, expected_errors,
        "unexpected ledger coverage errors"
    );
    assert!(!errors.iter().any(|error| error == "stale baseline noko"));
    assert!(errors.iter().any(|error| error == "stale baseline riela"));
}

#[test]
fn live_noko_does_not_require_a_pinned_baseline() {
    let (required, rows, diffs, mut baseline, mut observed) = fixtures();
    baseline.noko.sha256 = "per-run".into();
    observed.remove("noko");
    let errors = check(&CoverageInput {
        required: &required,
        known: &BTreeSet::new(),
        rows: &rows,
        differences: &diffs,
        baseline: &baseline,
        observed: &observed,
        run: None,
    });
    assert!(errors.is_empty(), "{errors:?}");
    observed.remove("riela");
    let errors = check(&CoverageInput {
        required: &required,
        known: &BTreeSet::new(),
        rows: &rows,
        differences: &diffs,
        baseline: &baseline,
        observed: &observed,
        run: None,
    });
    assert!(errors.iter().any(|e| e == "stale baseline riela"));
}

#[test]
fn proposed_differences_are_covered() {
    let (required, rows, mut differences, baseline, observed) = fixtures();
    differences[0].decision_ref = "PROPOSED: awaiting review".into();
    let errors = check(&CoverageInput {
        required: &required,
        known: &BTreeSet::new(),
        rows: &rows,
        differences: &differences,
        baseline: &baseline,
        observed: &observed,
        run: None,
    });
    assert!(errors.is_empty(), "{errors:?}");
}

#[test]
fn upstream_absent_difference_tests_require_inventory_mappings() {
    let (required, mut rows, mut differences, baseline, observed) = fixtures();
    let scenarios = [
        (
            "openrouter-decisions-upstream-absent",
            "feat-openrouter-decisions-decision-noul",
        ),
        ("opencode-acp-upstream-absent", "feat-acp-opencode-prompt"),
    ];
    for (id, scenario) in scenarios {
        let mut difference = differences[0].clone();
        difference.id.0 = id.into();
        difference.test.0 = scenario.into();
        difference.case_ids = vec![difference.test.clone()];
        differences.push(difference);
    }
    let evaluate = |rows: &[InventoryRow]| {
        check(&CoverageInput {
            required: &required,
            known: &BTreeSet::new(),
            rows,
            differences: &differences,
            baseline: &baseline,
            observed: &observed,
            run: None,
        })
    };
    let errors = evaluate(&rows);
    for (id, _) in scenarios {
        assert!(
            errors
                .iter()
                .any(|error| error
                    == &format!("difference {id} test is not assigned to a case and row")),
            "{errors:?}"
        );
    }
    for (_, scenario) in scenarios {
        rows[0].scenarios.push(noko_parity::CaseId(scenario.into()));
    }
    assert!(evaluate(&rows).is_empty());
}

fn parity_scenarios_and_rows() -> (BTreeSet<String>, Vec<InventoryRow>) {
    #[derive(serde::Deserialize)]
    struct Ledger {
        row: Vec<InventoryRow>,
    }
    #[derive(serde::Deserialize)]
    struct Differences {
        difference: Vec<Difference>,
    }
    #[derive(serde::Deserialize)]
    struct Case {
        id: String,
    }

    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let parity = root.join("testdata/parity");
    let inventory = parity.join("inventory");
    let mut rows: Vec<_> = ["features.toml", "plugins.toml"]
        .into_iter()
        .flat_map(|file| {
            let text = fs::read_to_string(inventory.join(file)).unwrap();
            toml::from_str::<Ledger>(&text).unwrap().row
        })
        .collect();
    let diagnostics =
        noko_parity::inventory::overlay::merge_diagnostics(&mut rows, &inventory.join("map"))
            .unwrap();
    let errors: Vec<_> = diagnostics
        .into_iter()
        .flat_map(|file| file.errors.into_iter().map(|error| error.message))
        .collect();
    assert!(errors.is_empty(), "invalid inventory overlays: {errors:?}");

    let features = parity.join("features");
    let mut scenarios = BTreeSet::new();
    for (directory, prefix) in [("openrouter-decisions", ""), ("acp", "opencode-")] {
        let mut count = 0;
        for entry in fs::read_dir(features.join(directory)).unwrap() {
            let path = entry.unwrap().path();
            let name = path.file_name().unwrap().to_string_lossy();
            if path
                .extension()
                .is_some_and(|extension| extension == "toml")
                && name.starts_with(prefix)
            {
                let case: Case = toml::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
                assert!(
                    scenarios.insert(case.id),
                    "duplicate case in {}",
                    path.display()
                );
                count += 1;
            }
        }
        assert!(count > 0, "no matching cases in {directory}");
    }
    let differences: Differences =
        toml::from_str(&fs::read_to_string(parity.join("differences.toml")).unwrap()).unwrap();
    for id in [
        "openrouter-decisions-upstream-absent",
        "opencode-acp-upstream-absent",
    ] {
        let difference = differences
            .difference
            .iter()
            .find(|difference| difference.id.0 == id)
            .unwrap_or_else(|| panic!("missing difference {id}"));
        assert!(
            !difference.case_ids.is_empty(),
            "difference {id} has no cases"
        );
        scenarios.extend(difference.case_ids.iter().map(|case| case.0.clone()));
    }
    (scenarios, rows)
}

fn unmapped_scenarios(scenarios: &BTreeSet<String>, rows: &[InventoryRow]) -> BTreeSet<String> {
    let mapped: BTreeSet<_> = rows
        .iter()
        .flat_map(|row| row.scenarios.iter().map(|case| case.0.clone()))
        .collect();
    scenarios.difference(&mapped).cloned().collect()
}

#[test]
fn checked_in_openrouter_and_opencode_cases_and_difference_cases_are_mapped() {
    let (scenarios, rows) = parity_scenarios_and_rows();
    let missing = unmapped_scenarios(&scenarios, &rows);
    assert!(missing.is_empty(), "unmapped parity scenarios: {missing:?}");
}

#[test]
fn unmapped_non_designated_openrouter_and_opencode_cases_are_reported() {
    let (scenarios, mut rows) = parity_scenarios_and_rows();
    let removed = BTreeSet::from([
        "feat-openrouter-decisions-error-402".to_owned(),
        "feat-acp-opencode-cancel".to_owned(),
    ]);
    assert!(removed.is_subset(&scenarios));
    assert!(unmapped_scenarios(&scenarios, &rows).is_empty());
    for row in &mut rows {
        row.scenarios.retain(|case| !removed.contains(&case.0));
    }
    assert_eq!(unmapped_scenarios(&scenarios, &rows), removed);
}
