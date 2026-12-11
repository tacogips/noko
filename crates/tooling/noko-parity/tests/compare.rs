use noko_parity::{
    CaseId, DifferenceId, ParityVerdict,
    report::{EvidencePaths, MatrixEntry, MatrixReport, ProductRevision, Revisions},
};

fn matrix_entry(case: &str, verdict: ParityVerdict) -> MatrixEntry {
    let product = ProductRevision {
        revision: "rev".into(),
        sha256: "digest".into(),
    };
    MatrixEntry {
        case: CaseId(case.into()),
        platform: "linux".into(),
        revisions: Revisions {
            riela: Some(product.clone()),
            noko: product,
        },
        verdict,
        comparisons: vec![],
        step_differences: vec![],
        evidence_paths: EvidencePaths {
            riela: Some("riela.json".into()),
            noko: Some("noko.json".into()),
        },
    }
}

#[test]
fn report_is_deterministic_and_keeps_provenance_and_all_verdicts() {
    let entries = vec![
        matrix_entry(
            "d",
            ParityVerdict::Inconclusive {
                reason: "missing".into(),
            },
        ),
        matrix_entry(
            "c",
            ParityVerdict::Mismatch {
                field: "events".into(),
                riela: 1.into(),
                noko: 2.into(),
            },
        ),
        matrix_entry(
            "b",
            ParityVerdict::IntendedDifference {
                difference: DifferenceId("DIFF-1".into()),
            },
        ),
        matrix_entry("a", ParityVerdict::Pass),
    ];
    let report = MatrixReport::new(entries.clone()).unwrap();
    let reversed = MatrixReport::new(entries.into_iter().rev().collect()).unwrap();
    let json = report.to_json().unwrap();
    assert_eq!(json, reversed.to_json().unwrap());
    let value: serde_json::Value = serde_json::from_str(&json).unwrap();
    assert_eq!(value["cases"][0]["case"], "a");
    assert_eq!(value["cases"][0]["revisions"]["riela"]["sha256"], "digest");
    assert_eq!(value["cases"][0]["evidence_paths"]["noko"], "noko.json");
    let summary = report.summary();
    for expected in [
        "Pass: 1",
        "IntendedDifference: 1",
        "Mismatch: 1",
        "Inconclusive: 1",
        "DIFF-1",
        "events",
        "missing",
    ] {
        assert!(
            summary.contains(expected),
            "missing {expected} in {summary}"
        );
    }
}

#[test]
fn normalization_rules_are_scoped_and_preserve_identity() {
    use noko_parity::{
        Normalization,
        normalize::{NormalizationContext, PathRoots, Term, normalize_pair},
    };
    use serde_json::json;
    let context = NormalizationContext {
        riela_paths: PathRoots {
            home: "/r/home".into(),
            project: "/r/project".into(),
            tmp: "/r/tmp".into(),
        },
        noko_paths: PathRoots {
            home: "/n/home".into(),
            project: "/n/project".into(),
            tmp: "/n/tmp".into(),
        },
        terms: vec![Term {
            id: "term".into(),
            field: "/name".into(),
            riela: "riela".into(),
            noko: "noko".into(),
            decision_ref: "D15".into(),
        }],
        monotonic: vec!["/timestamps".into()],
    };
    let mut riela = json!({"stdout":"id=r1", "event":"r1", "state":"r2", "timestamps":["2025-01-01T00:00:00Z","2025-01-02T00:00:00Z"], "home":"/r/home/a", "project":"/r/project/a", "tmp":"/r/tmp/a", "port":1234, "set":[2,1], "name":"riela", "meaningful":[1,2]});
    let mut noko = json!({"stdout":"id=n1", "event":"n1", "state":"n2", "timestamps":["2026-01-01T00:00:00Z","2026-01-02T00:00:00Z"], "home":"/n/home/a", "project":"/n/project/a", "tmp":"/n/tmp/a", "port":4321, "set":[1,2], "name":"noko", "meaningful":[1,2]});
    let rules = [
        ("regex:/stdout:[rn][0-9]+", "ephemeral-id"),
        ("/event", "ephemeral-id"),
        ("/state", "ephemeral-id"),
        ("/timestamps", "timestamp"),
        ("/home", "path"),
        ("/project", "path"),
        ("/tmp", "path"),
        ("/port", "port"),
        ("/set", "unordered-set"),
        ("/name", "term-map"),
    ]
    .map(|(path, rule)| Normalization {
        path: path.into(),
        rule: rule.into(),
    });
    normalize_pair(&mut riela, &mut noko, &rules, &context).unwrap();
    assert_eq!(riela, noko);
    assert!(
        riela["stdout"]
            .as_str()
            .unwrap()
            .contains(riela["event"].as_str().unwrap())
    );
    assert_ne!(riela["event"], riela["state"]);
    assert_eq!(riela["home"], "<HOME>/a");
    assert_eq!(riela["project"], "<PROJECT>/a");
    assert_eq!(riela["tmp"], "<TMP>/a");
    assert_eq!(riela["timestamps"], json!(["<TS>", "<TS>"]));
    assert_eq!(riela["port"], "<PORT>");
    assert_eq!(riela["meaningful"], json!([1, 2]));
}

#[test]
fn normalization_rejects_nonmonotonic_or_missing_evidence() {
    use noko_parity::{
        Normalization,
        normalize::{NormalizationContext, normalize_pair},
    };
    use serde_json::json;
    let context = NormalizationContext {
        monotonic: vec!["/times".into()],
        ..Default::default()
    };
    let rules = [Normalization {
        path: "/times".into(),
        rule: "timestamp".into(),
    }];
    let mut decreasing = json!({"times":["2025-01-02T00:00:00Z", "2025-01-01T00:00:00Z"]});
    let mut increasing = json!({"times":["2025-01-01T00:00:00Z", "2025-01-02T00:00:00Z"]});
    assert!(normalize_pair(&mut decreasing, &mut increasing, &rules, &context).is_err());
    let mut missing = json!({});
    assert!(normalize_pair(&mut missing, &mut increasing, &rules, &context).is_err());
}

fn comparison_fixture(
    rule: &str,
    projection: &str,
) -> (
    noko_parity::compare::Comparator,
    noko_parity::ParityCase,
    noko_parity::CaseEvidence,
    noko_parity::CaseEvidence,
) {
    use noko_parity::{
        CaseEvidence, ComparisonRule, Netguard, ParityCase, Step, StepEvidence, compare::Comparator,
    };
    let case = ParityCase {
        id: CaseId("case".into()),
        products: vec!["riela".into(), "noko".into()],
        expected_noko: None,
        netguard: Netguard::Proxy,
        fixture: None,
        private_fixture_dirs: vec![],
        agent_script: None,
        env: Default::default(),
        ports: vec![],
        steps: vec![Step::Wait { timeout_ms: 1 }],
        companions: vec![],
        mocks: vec![],
        http_mocks: vec![],
        normalize: vec![],
        compare: vec![ComparisonRule {
            projection_riela: None,
            projection_noko: None,
            projection: projection.into(),
            rule: rule.into(),
            before_step: None,
            after_step: None,
        }],
    };
    let step = StepEvidence {
        background_handle: None,
        exit: Some(0),
        exit_class: None,
        stdout: "ok".into(),
        stderr: String::new(),
        events: vec![],
        api_responses: vec![],
        fs_snapshot: serde_json::json!({}),
        mock_trace: vec![],
        mock_trace_delta: vec![],
        exec_log: vec![],
        egress_log: vec![],
        egress_delta: vec![],
    };
    let riela = CaseEvidence {
        case_id: case.id.clone(),
        product: "riela".into(),
        binary_sha256: "r".into(),
        steps: vec![step.clone()],
    };
    let noko = CaseEvidence {
        case_id: case.id.clone(),
        product: "noko".into(),
        binary_sha256: "n".into(),
        steps: vec![step],
    };
    let comparator = Comparator {
        netguard_available: true,
        riela_sha256: "r".into(),
        noko_sha256: "n".into(),
        normalization: Default::default(),
        expected: Default::default(),
        differences: vec![],
    };
    (comparator, case, riela, noko)
}

#[test]
fn comparison_rule_table_and_ordering_guards() {
    use noko_parity::{EvidenceComparator, Normalization};
    use serde_json::json;
    for rule in [
        "equivalent",
        "normalized",
        "schema",
        "exit-class",
        "side-effects",
        "event-order",
        "noko-contract",
        "absent",
    ] {
        let projection = match rule {
            "exit-class" => "/steps/0/exit",
            "side-effects" | "absent" => "/steps/0",
            "event-order" => "/steps/0/events",
            _ => "/steps/0/stdout",
        };
        let (mut comparator, mut case, mut r, mut n) = comparison_fixture(rule, projection);
        match rule {
            "normalized" => {
                r.steps[0].stdout = "r1".into();
                n.steps[0].stdout = "n1".into();
                case.normalize.push(Normalization {
                    path: projection.into(),
                    rule: "ephemeral-id".into(),
                });
            }
            "exit-class" => {
                r.steps[0].exit = Some(3);
                n.steps[0].exit = Some(4);
            }
            "side-effects" => {
                r.steps[0].mock_trace = vec![json!({"kind":"POST", "body":"a"})];
                n.steps[0].mock_trace = r.steps[0].mock_trace.clone();
            }
            "event-order" => {
                r.steps[0].events = vec![json!("a"), json!("b")];
                n.steps[0].events = vec![json!("a"), json!("extra"), json!("b")];
            }
            "noko-contract" => {
                comparator.expected.insert(projection.into(), json!("ok"));
            }
            "absent" => {
                n.steps[0].exit = Some(2);
                n.steps[0].stderr = "unknown command".into();
            }
            _ => {}
        }
        assert_eq!(
            comparator.compare(&case, &r, &n).unwrap(),
            ParityVerdict::Pass,
            "{rule}"
        );
        match rule {
            "exit-class" => n.steps[0].exit = Some(2),
            "side-effects" => n.steps[0].mock_trace[0]["body"] = json!("changed"),
            "event-order" => n.steps[0].events = vec![json!("b"), json!("a")],
            "noko-contract" | "equivalent" => n.steps[0].stdout = "changed".into(),
            "schema" => {
                case.compare[0].projection = "/steps/0/events".into();
                r.steps[0].events = vec![json!({"a":1})];
                n.steps[0].events = vec![json!({"a":"wrong"})];
            }
            "absent" => n.steps[0].stderr = "other error".into(),
            "normalized" => {
                case.compare[0].projection = "/steps/0/events".into();
                r.steps[0].events = vec![json!(1), json!(2)];
                n.steps[0].events = vec![json!(2), json!(1)];
            }
            _ => unreachable!(),
        }
        assert!(
            matches!(
                comparator.compare(&case, &r, &n).unwrap(),
                ParityVerdict::Mismatch { .. }
            ),
            "{rule}"
        );
    }
}

#[test]
fn filesystem_changes_compare_expected_paths_and_require_snapshots() {
    use noko_parity::{EvidenceComparator, Step};
    use serde_json::json;
    for (expected, after, count, outcome) in [
        (json!([]), json!({"a":"old"}), 2, "pass"),
        (
            json!(["a", "new"]),
            json!({"a":"changed", "new":"hash"}),
            2,
            "pass",
        ),
        (
            json!(["a"]),
            json!({"a":"changed", "new":"hash"}),
            2,
            "mismatch",
        ),
        (json!([]), json!({"a":"old"}), 1, "inconclusive"),
    ] {
        let (mut comparator, mut case, mut r, mut n) = comparison_fixture("fs-changes", "");
        case.compare[0].before_step = Some(0);
        case.compare[0].after_step = Some(1);
        comparator.expected.insert("".into(), expected);
        case.steps = (0..count)
            .map(|_| Step::FsSnapshot {
                root: None,
                exclude: vec![],
                paths: vec!["*".into()],
                timeout_ms: 100,
            })
            .collect();
        r.steps[0].fs_snapshot = json!({"a":"old"});
        if count == 2 {
            let mut last = r.steps[0].clone();
            last.fs_snapshot = after;
            r.steps.push(last);
        }
        n.steps = r.steps.clone();
        let verdict = comparator.compare(&case, &r, &n).unwrap();
        assert!(
            match outcome {
                "pass" => matches!(verdict, ParityVerdict::Pass),
                "mismatch" => matches!(verdict, ParityVerdict::Mismatch { .. }),
                _ => matches!(verdict, ParityVerdict::Inconclusive { .. }),
            },
            "{outcome}: {verdict:?}"
        );
    }
}

#[test]
fn missing_evidence_and_netguard_are_inconclusive() {
    use noko_parity::EvidenceComparator;
    let (mut comparator, case, r, mut n) = comparison_fixture("equivalent", "/steps/0/stdout");
    comparator.netguard_available = false;
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Inconclusive { .. }
    ));
    comparator.netguard_available = true;
    n.steps.clear();
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Inconclusive { .. }
    ));
}

#[test]
fn deferred_requires_matching_reviewed_contract() {
    use noko_parity::{Difference, DifferenceClass, EvidenceComparator, ExpectedNoko};
    let (mut comparator, case, r, mut n) = comparison_fixture("deferred", "/steps/0");
    comparator.differences.push(Difference {
        id: DifferenceId("D1".into()),
        case_ids: vec![case.id.clone()],
        class: DifferenceClass::Impl11Deferred,
        decision_ref: "decision".into(),
        origin: "test".into(),
        reason: "deferred".into(),
        expected_reference: None,
        expected_noko: ExpectedNoko {
            exit: Some(2),
            exit_class: None,
            error_class: "unsupported".into(),
            stdout_contract: "literal:no".into(),
        },
        test: case.id.clone(),
        closes_by: None,
    });
    n.steps[0].exit = Some(2);
    n.steps[0].stderr = r#"{"error_class":"unsupported"}"#.into();
    n.steps[0].stdout = "no".into();
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::IntendedDifference { .. }
    ));
    n.steps[0].stdout = "different".into();
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
}

#[test]
fn recorded_evidence_requires_current_baseline() {
    use noko_parity::compare::{RecordedEvidence, read_recorded};
    let (_, _, r, _) = comparison_fixture("equivalent", "/steps/0/stdout");
    let path =
        std::env::temp_dir().join(format!("noko-parity-recorded-{}.json", std::process::id()));
    std::fs::write(
        &path,
        serde_json::to_vec(&RecordedEvidence {
            baseline_digest: "current".into(),
            evidence: r.clone(),
        })
        .unwrap(),
    )
    .unwrap();
    assert_eq!(read_recorded(&path, "current").unwrap(), r);
    assert!(read_recorded(&path, "stale").is_err());
    assert!(read_recorded(&path, "").is_err());
    std::fs::remove_file(path).unwrap();
}

#[test]
fn terms_toml_fields_normalize_only_the_declared_field() {
    use noko_parity::{
        Normalization,
        normalize::{NormalizationContext, Term, normalize_pair},
    };
    use serde::Deserialize;
    use serde_json::json;
    #[derive(Deserialize)]
    struct Ledger {
        terms: Vec<Term>,
    }
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/parity/terms.toml");
    let ledger: Ledger = toml::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let context = NormalizationContext {
        terms: ledger.terms,
        ..Default::default()
    };
    let mut r = json!({"product":{"name":"riela", "other":"riela"}});
    let mut n = json!({"product":{"name":"noko", "other":"noko"}});
    let rules = [Normalization {
        path: "/product/name".into(),
        rule: "term-map".into(),
    }];
    normalize_pair(&mut r, &mut n, &rules, &context).unwrap();
    assert_eq!(r["product"]["name"], n["product"]["name"]);
    assert_ne!(r["product"]["other"], n["product"]["other"]);
}

#[test]
fn comparator_applies_declared_ledger_terms_to_real_evidence() {
    use noko_parity::{EvidenceComparator, Normalization, normalize::Term};
    use serde::Deserialize;
    #[derive(Deserialize)]
    struct Ledger {
        terms: Vec<Term>,
    }
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/parity/terms.toml");
    let ledger: Ledger = toml::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    for selector in ["cli.command", "TERM-0003"] {
        let (mut comparator, mut case, mut r, mut n) =
            comparison_fixture("normalized", "/steps/0/stdout");
        comparator.normalization.terms = ledger.terms.clone();
        case.normalize.push(Normalization {
            path: "/steps/0/stdout".into(),
            rule: format!("term-map:{selector}"),
        });
        r.steps[0].stdout = "addon".into();
        n.steps[0].stdout = "plugin".into();
        assert_eq!(
            comparator.compare(&case, &r, &n).unwrap(),
            ParityVerdict::Pass
        );

        // The same terminology in a field without a normalization stays distinct.
        r.steps[0].stderr = "addon".into();
        n.steps[0].stderr = "plugin".into();
        case.compare[0].projection = "/steps/0/stderr".into();
        assert!(matches!(
            comparator.compare(&case, &r, &n).unwrap(),
            ParityVerdict::Mismatch { .. }
        ));
    }
}

#[test]
fn side_effects_compare_written_paths_not_file_contents() {
    use noko_parity::EvidenceComparator;
    use serde_json::json;
    let (comparator, case, mut r, mut n) = comparison_fixture("side-effects", "/steps/0");
    r.steps[0].fs_snapshot = json!({"a": "hash-r", "b": "other-r"});
    n.steps[0].fs_snapshot = json!({"a": "hash-n", "b": "other-n"});
    assert_eq!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Pass
    );
    n.steps[0].fs_snapshot["extra"] = json!("hash");
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
}

#[test]
fn real_unverified_deferred_contract_cannot_pass() {
    use noko_parity::{Difference, DifferenceClass, EvidenceComparator};
    use serde::Deserialize;
    #[derive(Deserialize)]
    struct Ledger {
        difference: Vec<Difference>,
    }
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/parity/differences.toml");
    let ledger: Ledger = toml::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let difference = ledger
        .difference
        .into_iter()
        .find(|d| {
            d.class == DifferenceClass::Impl11Deferred
                && d.expected_noko.exit_class.as_deref() == Some("unverified")
        })
        .unwrap();
    let (mut comparator, mut case, mut r, mut n) = comparison_fixture("deferred", "/steps/0");
    case.id = difference.case_ids[0].clone();
    r.case_id = case.id.clone();
    n.case_id = case.id.clone();
    comparator.differences.push(difference);
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Inconclusive { .. }
    ));
}

#[test]
fn real_deferred_prose_is_not_mistaken_for_literal_output() {
    use noko_parity::{Difference, DifferenceClass, EvidenceComparator};
    use serde::Deserialize;
    #[derive(Deserialize)]
    struct Ledger {
        difference: Vec<Difference>,
    }
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/parity/differences.toml");
    let ledger: Ledger = toml::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let mut difference = ledger
        .difference
        .into_iter()
        .find(|d| d.class == DifferenceClass::Impl11Deferred && d.id.0 == "DIFF-0032")
        .unwrap();
    // Keep the real descriptive stdout contract while making the other fields
    // executable, so this test reaches the stdout-contract validation branch.
    difference.expected_noko.exit = Some(2);
    difference.expected_noko.exit_class = None;
    difference.expected_noko.error_class = "usage".into();
    let (mut comparator, mut case, mut r, mut n) = comparison_fixture("deferred", "/steps/0");
    case.id = difference.case_ids[0].clone();
    r.case_id = case.id.clone();
    n.case_id = case.id.clone();
    n.steps[0].exit = Some(2);
    n.steps[0].stderr = r#"{"error_class":"usage"}"#.into();
    n.steps[0].stdout = difference.expected_noko.stdout_contract.clone();
    comparator.differences.push(difference);
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Inconclusive { reason }
            if reason == "deferred stdout contract is descriptive, not executable"
    ));
}

#[test]
fn upstream_absent_requires_and_enforces_noko_contract() {
    let (cmp, mut case, _, mut noko) = comparison_fixture("upstream-absent", "$");
    case.products = vec!["noko".into()];
    case.expected_noko = Some(noko_parity::ExpectedNoko {
        exit: Some(0),
        exit_class: None,
        error_class: String::new(),
        stdout_contract: "literal:ok".into(),
    });
    assert!(matches!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Pass
    ));
    noko.steps[0].stdout = "wrong".into();
    assert!(matches!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Mismatch { .. }
    ));
    case.expected_noko.as_mut().unwrap().stdout_contract = "contains:rong".into();
    assert_eq!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Pass
    );
    case.expected_noko.as_mut().unwrap().stdout_contract = "contains:".into();
    assert!(matches!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Inconclusive { .. }
    ));
    case.expected_noko.as_mut().unwrap().exit = Some(-1);
    assert!(matches!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Inconclusive { .. }
    ));
}

#[test]
fn upstream_absent_checks_text_diagnostic() {
    let (cmp, mut case, _, mut noko) = comparison_fixture("upstream-absent", "$");
    case.products = vec!["noko".into()];
    case.expected_noko = Some(noko_parity::ExpectedNoko {
        exit: Some(0),
        exit_class: None,
        error_class: "stderr-contains:cgroup manager requires podman".into(),
        stdout_contract: "literal:ok".into(),
    });
    noko.steps[0].stderr = "invalid container registry (cgroup manager requires podman)".into();
    assert_eq!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Pass
    );
    noko.steps[0].stderr = "could not read the private container registry".into();
    assert!(matches!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Mismatch { .. }
    ));
    case.expected_noko.as_mut().unwrap().error_class = "stderr-contains:".into();
    assert!(matches!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Inconclusive { .. }
    ));
}

#[test]
fn upstream_absent_rejects_leaked_snapshot_directories() {
    let (cmp, mut case, _, mut noko) = comparison_fixture("upstream-absent", "/steps/1");
    case.products = vec!["noko".into()];
    case.expected_noko = Some(noko_parity::ExpectedNoko {
        exit: Some(0),
        exit_class: None,
        error_class: String::new(),
        stdout_contract: "literal:ok".into(),
    });
    let snapshot = || noko_parity::Step::FsSnapshot {
        root: None,
        exclude: vec![],
        paths: vec!["*".into()],
        timeout_ms: 100,
    };
    case.steps = vec![
        snapshot(),
        noko_parity::Step::Wait { timeout_ms: 1 },
        snapshot(),
    ];
    case.compare.push(noko_parity::ComparisonRule {
        projection: "/".into(),
        projection_riela: None,
        projection_noko: None,
        rule: "fs-changes".into(),
        before_step: Some(0),
        after_step: Some(2),
    });
    noko.steps = vec![noko.steps[0].clone(); 3];
    assert_eq!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Pass
    );
    noko.steps[2].fs_snapshot = serde_json::json!({"native-state/run-leaked/":"directory"});
    assert!(matches!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Mismatch { .. }
    ));
}

#[test]
fn side_effects_can_compare_only_the_current_step_trace() {
    use noko_parity::EvidenceComparator;
    use serde_json::json;

    let (comparator, case, mut r, mut n) =
        comparison_fixture("side-effects", "/steps/0/mock_trace_delta");
    r.steps[0].mock_trace = vec![json!({"method":"POST", "body":"old"})];
    n.steps[0].mock_trace = vec![json!({"method":"POST", "body":"different history"})];
    r.steps[0].mock_trace_delta = vec![json!({"method":"POST", "body":"current"})];
    n.steps[0].mock_trace_delta = r.steps[0].mock_trace_delta.clone();
    assert_eq!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Pass
    );
    n.steps[0].mock_trace_delta[0]["body"] = json!("changed");
    assert_ne!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Pass
    );
}

#[test]
fn expected_signal_class_is_distinct_and_unverified_is_inconclusive() {
    let (cmp, mut case, _, mut noko) = comparison_fixture("upstream-absent", "$");
    case.products = vec!["noko".into()];
    case.expected_noko = Some(noko_parity::ExpectedNoko {
        exit: None,
        exit_class: Some("signaled".into()),
        error_class: String::new(),
        stdout_contract: "literal:ok".into(),
    });
    noko.steps[0].exit = None;
    noko.steps[0].exit_class = Some("signaled".into());
    assert_eq!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Pass
    );
    case.expected_noko.as_mut().unwrap().exit_class = Some("unverified".into());
    assert!(matches!(
        cmp.compare_upstream_absent(&case, &noko),
        ParityVerdict::Inconclusive { .. }
    ));
}

#[test]
fn noko_only_matrix_omits_riela_revision() {
    let mut entry = matrix_entry("noko-only", ParityVerdict::Pass);
    entry.revisions.riela = None;
    entry.evidence_paths.riela = None;
    let json = serde_json::to_value(entry).unwrap();
    assert!(json["revisions"].get("riela").is_none());
}

#[test]
fn proposed_deferred_difference_is_reported_separately() {
    use noko_parity::{Difference, EvidenceComparator};
    let difference: Difference = toml::from_str("id='DIFF-P'\ncase_ids=['case']\nclass='impl11-deferred'\ndecision_ref='PROPOSED: pending'\norigin='test'\nreason='test'\ntest='case'\n[expected_noko]\nexit=0\nerror_class='none'\nstdout_contract='literal:ok'").unwrap();
    let (mut comparator, mut case, mut r, mut n) = comparison_fixture("deferred", "/steps/0");
    case.id = difference.case_ids[0].clone();
    r.case_id = case.id.clone();
    n.case_id = case.id.clone();
    n.steps[0].exit = Some(0);
    n.steps[0].stderr = r#"{"error_class":"none"}"#.into();
    n.steps[0].stdout = "ok".into();
    comparator.differences.push(difference);
    let verdict = comparator.compare(&case, &r, &n).unwrap();
    assert!(matches!(verdict, ParityVerdict::ProposedDifference { .. }));
    let report = MatrixReport::new(vec![matrix_entry("case", verdict)]).unwrap();
    assert!(report.summary().contains("IntendedDifference(proposed)"));
    assert!(report.summary().contains("Proposed: 1"));
}

#[test]
fn report_lists_evaluated_rules_overrides_and_proposed_cases() {
    use noko_parity::ComparisonRule;
    let mut entry = matrix_entry(
        "case-a",
        ParityVerdict::ProposedDifference {
            difference: DifferenceId("DIFF-P".into()),
        },
    );
    entry.step_differences.push(DifferenceId("DIFF-P".into()));
    entry.comparisons = vec![
        ComparisonRule {
            projection_riela: None,
            projection_noko: None,
            rule: "equivalent".into(),
            projection: "/steps/0/stdout".into(),
            before_step: None,
            after_step: None,
        },
        ComparisonRule {
            projection_riela: None,
            projection_noko: None,
            rule: "fs-changes".into(),
            projection: String::new(),
            before_step: Some(1),
            after_step: Some(2),
        },
    ];
    let report = MatrixReport::new(vec![entry]).unwrap();
    let json: serde_json::Value = serde_json::from_str(&report.to_json().unwrap()).unwrap();
    assert_eq!(
        json["cases"][0]["comparisons"][0]["projection"],
        "/steps/0/stdout"
    );
    assert_eq!(json["cases"][0]["comparisons"][1]["before_step"], 1);
    assert_eq!(json["cases"][0]["step_differences"][0], "DIFF-P");
    let summary = report.summary();
    assert!(summary.contains("equivalent: /steps/0/stdout"));
    assert!(summary.contains("snapshot steps 1 -> 2"));
    assert!(summary.contains("step override: DIFF-P"));
    assert!(summary.contains("Proposed differences awaiting ratification:\n  DIFF-P: case-a"));
}

#[test]
fn comparison_trace_contains_only_rules_evaluated_before_mismatch() {
    let (comparator, mut case, r, mut n) = comparison_fixture("equivalent", "/steps/0/exit");
    let mut second = case.compare[0].clone();
    second.projection = "/steps/0/stdout".into();
    case.compare.push(second);
    let mut third = case.compare[0].clone();
    third.projection = "/steps/0/stderr".into();
    case.compare.push(third);
    n.steps[0].stdout = "different".into();
    let mut evaluated = Vec::new();
    assert!(matches!(
        comparator
            .compare_traced(&case, &r, &n, &mut evaluated)
            .unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
    assert_eq!(evaluated, case.compare[..2]);
}

#[test]
fn product_projections_compare_distinct_paths_and_fail_closed() {
    use noko_parity::EvidenceComparator;
    use serde_json::json;
    let (comparator, mut case, mut r, mut n) =
        comparison_fixture("equivalent", "/steps/0/events/0/value");
    case.compare[0].projection_riela = Some("/steps/0/events/0/rootOutput/value".into());
    case.compare[0].projection_noko = Some("/steps/0/events/0/output/value".into());
    r.steps[0].events = vec![json!({"rootOutput":{"value":42}})];
    n.steps[0].events = vec![json!({"output":{"value":42}})];
    assert_eq!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Pass
    );
    n.steps[0].events = vec![json!({"output":{"value":43}})];
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
    n.steps[0].events.clear();
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Inconclusive { .. }
    ));
}

#[test]
fn workflow_root_output_is_compared_on_both_products() {
    use noko_parity::EvidenceComparator;
    use serde_json::json;
    let (comparator, case, mut r, mut n) =
        comparison_fixture("equivalent", "/steps/0/events/0/rootOutput/text");
    r.steps[0].events = vec![json!({"rootOutput":{"text":"answer"}})];
    n.steps[0].events = vec![json!({"rootOutput":{"text":"answer"},"output":{"text":"other"}})];
    assert_eq!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Pass
    );
    n.steps[0].events = vec![json!({"rootOutput":{"text":"other"},"output":{"text":"answer"}})];
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
}

#[test]
fn noko_contract_does_not_require_upstream_projection() {
    use noko_parity::EvidenceComparator;
    use serde_json::json;
    let (mut comparator, mut case, r, mut n) =
        comparison_fixture("noko-contract", "/steps/0/stdout");
    case.compare[0].projection_riela = Some("/missing".into());
    comparator
        .expected
        .insert("/steps/0/stdout".into(), json!("expected"));
    n.steps[0].stdout = "expected".into();
    assert_eq!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Pass
    );
    n.steps[0].stdout = "wrong".into();
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
}

#[test]
fn expected_filesystem_changes_are_noko_contract() {
    use noko_parity::{EvidenceComparator, Step};
    use serde_json::json;
    let (mut comparator, mut case, mut r, mut n) = comparison_fixture("fs-changes", "/unused");
    case.compare[0].before_step = Some(0);
    case.compare[0].after_step = Some(1);
    case.steps = (0..2)
        .map(|_| Step::FsSnapshot {
            root: None,
            exclude: vec![],
            paths: vec!["*".into()],
            timeout_ms: 100,
        })
        .collect();
    r.steps.push(r.steps[0].clone());
    n.steps.push(n.steps[0].clone());
    r.steps[0].fs_snapshot = json!({});
    r.steps[1].fs_snapshot = json!({"upstream":"hash"});
    n.steps[0].fs_snapshot = json!({});
    n.steps[1].fs_snapshot = json!({"noko":"hash"});
    comparator
        .expected
        .insert("/unused".into(), json!(["noko"]));
    assert_eq!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Pass
    );
    n.steps[1].fs_snapshot = json!({});
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
}

#[test]
fn proposed_difference_checks_noko_only_filesystem_and_key_projection() {
    use noko_parity::{ComparisonRule, Difference, EvidenceComparator, Step};
    use serde_json::json;
    let difference: Difference = toml::from_str("id='DIFF-P'\ncase_ids=['case']\nclass='impl11-deferred'\ndecision_ref='PROPOSED: pending'\norigin='test'\nreason='test'\ntest='case'\n[expected_noko]\nexit=0\nerror_class='none'\nstdout_contract='literal:ok'").unwrap();
    let (mut comparator, mut case, mut r, mut n) = comparison_fixture("deferred", "/steps/0");
    n.steps[0].stderr = r#"{"error_class":"none"}"#.into();
    case.steps[0] = Step::FsSnapshot {
        root: None,
        exclude: vec![],
        paths: vec!["*".into()],
        timeout_ms: 100,
    };
    case.steps.push(Step::FsSnapshot {
        root: None,
        exclude: vec![],
        paths: vec!["*".into()],
        timeout_ms: 100,
    });
    r.steps.push(r.steps[0].clone());
    n.steps.push(n.steps[0].clone());
    n.steps[0].fs_snapshot = json!({});
    n.steps[1].fs_snapshot = json!({"registry.json": "hash"});
    case.compare.push(ComparisonRule {
        projection: "/changes".into(),
        projection_noko: None,
        projection_riela: Some("/missing".into()),
        rule: "fs-changes".into(),
        before_step: Some(0),
        after_step: Some(1),
    });
    case.compare.push(ComparisonRule {
        projection: "/key".into(),
        projection_noko: Some("/steps/1/fs_snapshot/registry.json".into()),
        projection_riela: Some("/missing".into()),
        rule: "noko-contract".into(),
        before_step: None,
        after_step: None,
    });
    comparator
        .expected
        .insert("/changes".into(), json!(["registry.json"]));
    comparator.expected.insert("/key".into(), json!("hash"));
    comparator.differences.push(difference);
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::ProposedDifference { .. }
    ));
    n.steps[1].fs_snapshot = json!({"registry.json": "changed"});
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
    n.steps[1].fs_snapshot = json!({});
    assert!(matches!(
        comparator.compare(&case, &r, &n).unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
}
