use noko_audit::ledger::load_ledgers;
use noko_audit::{
    AuditCategory, DefectRow, DefectStatus, Disposition, EvidenceInputs, FrozenInventory,
    GateEvidence, Ledgers, SourceOrigin, TraceRow, audit_with_evidence,
    extract_required_defect_ids, extract_required_ids, load_frozen_inventory,
};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
};
use tempfile::TempDir;

fn write(path: impl AsRef<Path>, contents: &str) {
    fs::write(path, contents).expect("write fixture");
}
fn setup() -> TempDir {
    let dir = tempfile::tempdir().expect("tempdir");
    for name in ["defects", "gaps", "drift"] {
        write(dir.path().join(format!("{name}.toml")), "schema = 1\n");
    }
    write(
        dir.path().join("traceability.toml"),
        "schema = 1\ninclude = [\"a.toml\"]\n",
    );
    write(dir.path().join("a.toml"), "schema = 1\n");
    write(
        dir.path().join("frozen-inventory.toml"),
        r#"schema = 1
decision = "D-AUDIT-NO-UPSTREAM"
frozen_at = "ea2b03859149a0cd46abc4326803418ca1968ba8"
riela_revision = "53f3a229bb03d7950df28ec8749c1f98c2635b47"
vemna_revision = "515c89c129a340a0c0ff8cebf3b03c4577e4d6e8"
ids = ["synthetic:required"]
addons = []
surface_cli = ["cli:voice devices"]
"#,
    );
    dir
}
fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..")
}
fn gates() -> GateEvidence {
    GateEvidence {
        formal_clean: true,
        archtest_clean: true,
        supply_chain_clean: true,
    }
}
fn fixture_row(id: &str) -> TraceRow {
    TraceRow {
        id: id.into(),
        origin: SourceOrigin::Both,
        category: AuditCategory::Subsystem,
        disposition: Disposition::Ported,
        exclusion_reason: None,
        rust_targets: vec!["Cargo.toml".into()],
        plan_ref: Some("impl-plans/README.md#section".into()),
        test_evidence: vec!["binary test".into()],
        lean_spec: None,
    }
}
fn ledger(frozen: &FrozenInventory) -> Ledgers {
    Ledgers {
        rows: extract_required_ids(&root(), frozen)
            .expect("IDs")
            .iter()
            .map(|id| fixture_row(id))
            .collect(),
        defects: extract_required_defect_ids(&root())
            .expect("defect IDs")
            .into_iter()
            .map(|id| DefectRow {
                id,
                upstream_ref: "upstream".into(),
                status: DefectStatus::Remediated,
                remediation_ref: "fix".into(),
                verifier_ref: "test".into(),
            })
            .collect(),
        ..Ledgers::default()
    }
}
fn test_list(dir: &Path) -> PathBuf {
    let file = dir.join("list.json");
    write(
        &file,
        r#"{"rust-suites":{"binary":{"testcases":{"test":{}}}}}"#,
    );
    file
}

#[test]
fn rejects_unsafe_duplicate_missing_and_unknown_includes() {
    let dir = setup();
    for include in ["../escape.toml", "/tmp/absolute.toml", "missing.toml"] {
        write(
            dir.path().join("traceability.toml"),
            &format!("schema = 1\ninclude = [{include:?}]\n"),
        );
        let error = load_ledgers(dir.path()).expect_err("unsafe include must fail");
        assert!(error.to_string().contains("include"));
    }
    write(
        dir.path().join("traceability.toml"),
        "schema = 1\ninclude = [\"a.toml\", \"a.toml\"]\n",
    );
    assert!(
        load_ledgers(dir.path())
            .expect_err("duplicate")
            .to_string()
            .contains("include")
    );
    write(
        dir.path().join("traceability.toml"),
        "schema = 1\ninclude = []\n",
    );
    assert!(load_ledgers(dir.path()).is_err());
    write(
        dir.path().join("traceability.toml"),
        "schema = 1\ninclude = [\"a.toml\"]\n",
    );
    write(dir.path().join("a.toml"), "schema = 1\nunknown = true\n");
    let error = load_ledgers(dir.path())
        .expect_err("unknown field")
        .to_string();
    assert!(
        error.contains("a.toml") && error.contains("unknown"),
        "{error}"
    );
}

#[cfg(unix)]
#[test]
fn rejects_symlink_escape() {
    let dir = setup();
    let outside = tempfile::NamedTempFile::new().expect("outside");
    std::os::unix::fs::symlink(outside.path(), dir.path().join("link.toml")).expect("symlink");
    write(
        dir.path().join("traceability.toml"),
        "schema = 1\ninclude = [\"link.toml\"]\n",
    );
    assert!(
        load_ledgers(dir.path())
            .expect_err("escape")
            .to_string()
            .contains("include")
    );
}

#[test]
fn duplicate_rows_across_fragments_are_reported() {
    let dir = setup();
    let row = "schema = 1\n[[row]]\nid = \"duplicate\"\norigin = \"both\"\ncategory = \"subsystem\"\ndisposition = \"ported\"\nrust_targets = [\"Cargo.toml\"]\nplan_ref = \"impl-plans/README.md\"\ntest_evidence = [\"binary test\"]\n";
    write(dir.path().join("a.toml"), row);
    write(dir.path().join("b.toml"), row);
    write(
        dir.path().join("traceability.toml"),
        "schema = 1\ninclude = [\"a.toml\", \"b.toml\"]\n",
    );
    let loaded = load_ledgers(dir.path()).expect("load");
    let frozen = load_frozen_inventory(dir.path()).expect("frozen");
    let report = noko_audit::audit(&root(), &frozen, &loaded, &gates()).expect("audit");
    assert_eq!(report.duplicate_row_ids, ["duplicate"]);
}

#[test]
fn missing_evidence_and_invalid_waivers_fail_closed() {
    let dir = setup();
    let frozen = load_frozen_inventory(dir.path()).expect("frozen");
    let evidence = EvidenceInputs {
        nextest_list: test_list(dir.path()),
    };
    let mut ledger = ledger(&frozen);
    assert!(
        audit_with_evidence(&root(), &frozen, &ledger, &gates(), &evidence)
            .expect("audit")
            .ready
    );
    let id = ledger.rows[0].id.clone();
    ledger.rows[0].rust_targets = vec!["missing-file".into()];
    ledger.rows[0].plan_ref = Some("impl-plans/missing.md".into());
    ledger.rows[0].test_evidence = vec!["binary missing".into()];
    for (reference, invalid) in [("D99999", true), ("owner", true), ("D25", false)] {
        ledger.defects[0].status = DefectStatus::WaivedByOwner;
        ledger.defects[0].remediation_ref = reference.into();
        let report =
            audit_with_evidence(&root(), &frozen, &ledger, &gates(), &evidence).expect("audit");
        assert!(!report.ready);
        assert_eq!(report.unverified_target_ids, std::slice::from_ref(&id));
        assert_eq!(report.unverified_plan_ids, std::slice::from_ref(&id));
        assert_eq!(report.unverified_test_ids, std::slice::from_ref(&id));
        assert_eq!(!report.invalid_waiver_ids.is_empty(), invalid);
    }
}

#[derive(serde::Serialize)]
struct Fragment {
    schema: u32,
    row: Vec<noko_audit::wire::TraceRow>,
}
#[derive(serde::Serialize)]
struct Defects {
    schema: u32,
    defect: Vec<noko_audit::wire::DefectRow>,
}

#[test]
fn cli_exit_codes_and_gate_logs() {
    let dir = setup();
    let frozen = load_frozen_inventory(dir.path()).expect("frozen");
    let complete = ledger(&frozen);
    let rows = complete.rows.into_iter().map(Into::into).collect();
    let defects = complete.defects.into_iter().map(Into::into).collect();
    write(
        dir.path().join("a.toml"),
        &toml::to_string(&Fragment {
            schema: 1,
            row: rows,
        })
        .expect("rows"),
    );
    write(
        dir.path().join("defects.toml"),
        &toml::to_string(&Defects {
            schema: 1,
            defect: defects,
        })
        .expect("defects"),
    );
    let list = test_list(dir.path());
    let gate = dir.path().join("gate.log");
    write(&gate, "cargo test\nREVISION=abc\nEXIT_STATUS=0\n");
    write(
        dir.path().join("matrix.toml"),
        "[[area]]\nname = 'test'\n[[area.gate]]\nid = 'formal-verify'\ncommand = 'cargo test'\nevidence = ['gate.log']\nrequired = true\n[[area.gate]]\nid = 'archtest'\ncommand = 'cargo test'\nevidence = ['gate.log']\nrequired = true\n[[area.gate]]\nid = 'supply-chain'\ncommand = 'cargo test'\nevidence = ['gate.log']\nrequired = true\n",
    );
    write(dir.path().join("decisions.md"), "");
    let run = |_gate_file: &Path| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko-audit"));
        command
            .current_dir(root())
            .env("HOME", dir.path())
            .env("NOKO_STATE_DIR", dir.path().join("state"));
        command
            .arg("check")
            .arg("--ledgers")
            .arg(dir.path())
            .arg("--nextest-list")
            .arg(&list);
        command
            .arg("--matrix")
            .arg(dir.path().join("matrix.toml"))
            .arg("--root")
            .arg(dir.path())
            .arg("--head")
            .arg("abc")
            .arg("--decisions")
            .arg(dir.path().join("decisions.md"));
        command.output().expect("CLI")
    };
    let output = run(&gate);
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    for contents in [
        "cargo test\noutput\n",
        "cargo test\nEXIT_STATUS=1\n",
        "EXIT_STATUS=0\n",
    ] {
        write(&gate, contents);
        assert_eq!(run(&gate).status.code(), Some(1));
    }
    fs::remove_file(&gate).expect("remove gate");
    assert_eq!(run(&gate).status.code(), Some(1));
    let usage = Command::new(env!("CARGO_BIN_EXE_noko-audit"))
        .env("HOME", dir.path())
        .env("NOKO_STATE_DIR", dir.path().join("state"))
        .output()
        .expect("CLI");
    assert_eq!(usage.status.code(), Some(2));
    let removed_option = Command::new(env!("CARGO_BIN_EXE_noko-audit"))
        .current_dir(root())
        .args(["check", "--trees", "x"])
        .output()
        .expect("CLI");
    assert_eq!(removed_option.status.code(), Some(2));
    fs::remove_file(dir.path().join("a.toml")).expect("remove fragment");
    assert_eq!(run(&gate).status.code(), Some(3));
}
