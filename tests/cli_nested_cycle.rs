#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use std::path::Path;

#[test]
fn nested_cycle_reports_specific_error_class() {
    let env = IsolatedNokoEnv::new();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("testdata/parity/features/impl11-nested/fixtures/cycle/noko");
    for name in ["worker", "parent"] {
        env.register_workflow_path(&fixture.join(name));
    }
    let scenario = fixture.join("parent/mock-scenario.json");
    let result = env
        .command()
        .args([
            "workflow",
            "run",
            "parent",
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--output",
            "json",
        ])
        .output()
        .unwrap();
    assert!(!result.status.success());
    let stderr = String::from_utf8_lossy(&result.stderr);
    assert!(stderr.contains("external_callee_cycle"), "{stderr}");
    assert!(!stderr.contains("EXECUTION_FAILED"), "{stderr}");
}
