use std::{path::Path, process::Command};

#[test]
fn nested_cycle_reports_specific_error_class() {
    let home = tempfile::tempdir().unwrap();
    let work = tempfile::tempdir().unwrap();
    let home_path = home.path().canonicalize().unwrap();
    let work_path = work.path().canonicalize().unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("testdata/parity/features/impl11-nested/fixtures/cycle/noko");
    let command = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env("HOME", &home_path)
            .env("NOKO_STATE_DIR", work_path.join("state"))
            .current_dir(&work_path)
            .args(args)
            .output()
            .unwrap()
    };
    for name in ["worker", "parent"] {
        let path = fixture.join(name);
        let result = command(&["workflow", "register", path.to_str().unwrap(), "--mutable"]);
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
    }
    let scenario = fixture.join("parent/mock-scenario.json");
    let store = work_path.join("sessions");
    let result = command(&[
        "workflow",
        "run",
        "parent",
        "--workflow-definition-dir",
        fixture.to_str().unwrap(),
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--session-store",
        store.to_str().unwrap(),
        "--output",
        "json",
    ]);
    assert!(!result.status.success());
    let stderr = String::from_utf8_lossy(&result.stderr);
    assert!(stderr.contains("external_callee_cycle"), "{stderr}");
    assert!(!stderr.contains("EXECUTION_FAILED"), "{stderr}");
}
