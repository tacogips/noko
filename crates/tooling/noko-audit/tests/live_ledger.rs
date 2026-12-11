use noko_audit::live::{LiveCase, LiveDecisions, LiveLedger, LiveReport, validate_live};
use std::{fs, path::Path, process::Command};

fn cases() -> Vec<LiveCase> {
    (1..=10)
        .map(|n| LiveCase {
            id: format!("V{n}"),
            description: "synthetic".into(),
            commands: vec![vec!["test".into()]],
            kinko_secrets: vec![],
            gates: vec![],
            status: "waived".into(),
            date: None,
            revision: None,
            command: None,
            observed: None,
            result: None,
            waiver_ref: Some("D1".into()),
            evidence_path: None,
        })
        .collect()
}
fn report(cases: &[LiveCase], root: &Path) -> LiveReport {
    validate_live(
        cases,
        &LiveDecisions {
            text: "- D1: owner decision",
            root,
        },
    )
}
fn assert_error(rows: &[LiveCase], root: &Path, expected: &str) {
    let report = report(rows, root);
    assert!(!report.ready);
    assert!(
        report.errors.iter().any(|error| error == expected),
        "{:?}",
        report.errors
    );
}
fn passing(row: &mut LiveCase, path: &str) {
    row.status = "pass".into();
    row.date = Some("2026-12-05T12:00:00Z".into());
    row.revision = Some("a".repeat(40));
    row.command = Some("test".into());
    row.observed = Some("passed".into());
    row.evidence_path = Some(path.into());
}
#[test]
fn missing_and_duplicate_cases_fail() {
    let mut rows = cases();
    rows.pop();
    assert_error(&rows, Path::new("."), "V10: missing case");
    let mut rows = cases();
    rows.push(rows[0].clone());
    assert_error(&rows, Path::new("."), "V1: unknown or duplicate case");
}
#[test]
fn waiver_must_reference_known_decision() {
    let mut rows = cases();
    rows[0].waiver_ref = None;
    assert_error(&rows, Path::new("."), "V1: invalid waiver");
    rows[0].waiver_ref = Some("D123456".into());
    assert_error(&rows, Path::new("."), "V1: invalid waiver");
    rows[0].waiver_ref = Some("D1".into());
    assert!(report(&rows, Path::new(".")).ready);
}
#[test]
fn passing_evidence_must_exist_and_not_skip() {
    let tmp = tempfile::tempdir().unwrap();
    let mut rows = cases();
    passing(&mut rows[0], "test.log");
    assert_error(&rows, tmp.path(), "V1: invalid pass evidence");
    fs::write(tmp.path().join("test.log"), "SKIP test\nEXIT_STATUS=0\n").unwrap();
    assert_error(&rows, tmp.path(), "V1: invalid pass evidence");
    fs::write(tmp.path().join("test.log"), "test failed\nEXIT_STATUS=1\n").unwrap();
    assert_error(&rows, tmp.path(), "V1: invalid pass evidence");
    fs::write(
        tmp.path().join("test.log"),
        "test result: ok. 0 passed; 0 failed; 0 ignored\nEXIT_STATUS=0\n",
    )
    .unwrap();
    assert_error(&rows, tmp.path(), "V1: invalid pass evidence");
    fs::write(
        tmp.path().join("test.log"),
        "test result: ok. 1 passed; 0 failed; 1 ignored\nEXIT_STATUS=0\n",
    )
    .unwrap();
    assert_error(&rows, tmp.path(), "V1: invalid pass evidence");
    for summary in [
        "test result: FAILED. 1 passed; 1 failed; 0 ignored",
        "Summary [0.1s] 2 tests run: 1 passed, 1 failed, 0 skipped",
    ] {
        fs::write(
            tmp.path().join("test.log"),
            format!("{summary}\nEXIT_STATUS=0\n"),
        )
        .unwrap();
        assert_error(&rows, tmp.path(), "V1: invalid pass evidence");
    }
    fs::write(tmp.path().join("test.log"), "test skip_marker_name ... ok\ntest result: ok. 1 passed; 0 failed; 0 ignored\nEXIT_STATUS=0\n").unwrap();
    assert!(report(&rows, tmp.path()).ready);
    let child = tmp.path().join("child");
    fs::create_dir(&child).unwrap();
    rows[0].evidence_path = Some("../test.log".into());
    assert_error(&rows, &child, "V1: invalid pass evidence");
}
#[test]
fn fully_passed_ledger_succeeds() {
    let tmp = tempfile::tempdir().unwrap();
    let mut rows = cases();
    for row in &mut rows {
        let path = format!("{}.log", row.id);
        fs::write(
            tmp.path().join(&path),
            "Summary [0.1s] 1 test run: 1 passed, 0 skipped\nEXIT_STATUS=0\n",
        )
        .unwrap();
        passing(row, &path);
    }
    assert!(report(&rows, tmp.path()).ready);
}

#[test]
fn waiver_must_be_a_decision_entry() {
    let rows = cases();
    let dir = tempfile::tempdir().unwrap();
    for text in [
        "The owner mentioned D1 in prose",
        "- D10: other",
        "## D10 other",
    ] {
        assert!(
            !validate_live(
                &rows,
                &LiveDecisions {
                    text,
                    root: dir.path()
                }
            )
            .ready
        );
    }
    for text in ["| D1 | accepted |", "## D1 accepted", "- D1: accepted"] {
        assert!(
            validate_live(
                &rows,
                &LiveDecisions {
                    text,
                    root: dir.path()
                }
            )
            .ready
        );
    }
}

#[test]
fn unknown_case_fields_are_rejected() {
    let text = fs::read_to_string(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/audit/live-evidence.toml"),
    )
    .unwrap();
    let text = text.replacen("[[case]]", "[[case]]\nwaiverr_ref = \"D1\"", 1);
    assert!(toml::from_str::<LiveLedger>(&text).is_err());
}

#[test]
fn live_cli_exit_codes_reflect_readiness_and_input_errors() {
    let dir = tempfile::tempdir().unwrap();
    let ledger = dir.path().join("ledger.toml");
    let decisions = dir.path().join("decisions.md");
    fs::write(&decisions, "- D1: owner decision\n").unwrap();
    let text = (1..=10).map(|n| format!("[[case]]\nid = \"V{n}\"\ndescription = \"synthetic\"\ncommands = []\nkinko_secrets = []\ngates = []\nstatus = \"waived\"\nwaiver_ref = \"D1\"\n")).collect::<String>();
    let run = || {
        Command::new(env!("CARGO_BIN_EXE_noko-audit"))
            .args(["live", "--ledger"])
            .arg(&ledger)
            .arg("--decisions")
            .arg(&decisions)
            .arg("--root")
            .arg(dir.path())
            .output()
            .unwrap()
            .status
            .code()
    };
    fs::write(&ledger, &text).unwrap();
    assert_eq!(run(), Some(0));
    fs::write(
        &ledger,
        text.replace("status = \"waived\"", "status = \"not-run\""),
    )
    .unwrap();
    assert_eq!(run(), Some(1));
    fs::write(&ledger, "invalid = [").unwrap();
    assert_eq!(run(), Some(3));
}
#[test]
fn conflicting_status_and_result_fail() {
    let mut rows = cases();
    rows[0].status = "fail".into();
    rows[0].result = Some("waived".into());
    assert_error(&rows, Path::new("."), "V1: inconsistent status and result");
    rows[0].status = "not-run".into();
    assert!(report(&rows, Path::new(".")).ready);
}
#[test]
fn committed_ledger_is_not_run_or_waived() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let ledger: LiveLedger = toml::from_str(
        &fs::read_to_string(root.join("testdata/audit/live-evidence.toml")).unwrap(),
    )
    .unwrap();
    let decisions = fs::read_to_string(root.join("impl-plans/records/p7-decisions.md")).unwrap();
    let report = validate_live(
        &ledger.case,
        &LiveDecisions {
            text: &decisions,
            root: &root,
        },
    );
    // The committed ledger never claims an owner-run pass; each case is either
    // not run or waived by a recorded numbered owner decision (D37 for 1.0).
    assert!(report.errors.is_empty(), "{:?}", report.errors);
    assert_eq!(ledger.case.len(), 10);
    let waived = ledger.case.iter().filter(|c| c.status == "waived").count();
    assert_eq!(waived + report.not_run.len(), 10);
    assert_eq!(report.ready, report.not_run.is_empty());
}
#[test]
fn runner_refuses_without_opt_in() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let status = Command::new("/bin/bash")
        .arg(root.join("scripts/p10/live.sh"))
        .args(["--case", "V3"])
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .status()
        .unwrap();
    assert!(!status.success());
}
