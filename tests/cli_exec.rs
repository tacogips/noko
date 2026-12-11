use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    process::{Command, Output},
};

struct Harness {
    root: tempfile::TempDir,
    fixture: PathBuf,
    scenario: PathBuf,
    store: PathBuf,
}

impl Harness {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
        let scenario = root.path().canonicalize().unwrap().join("scenario.json");
        std::fs::write(&scenario, r#"{"mode":"strict","nodes":{"one":[{"error":"unselected step executed"}],"two":[{"output":{"value":2}}]}}"#).unwrap();
        let store = root.path().canonicalize().unwrap().join("sessions");
        Self {
            root,
            fixture,
            scenario,
            store,
        }
    }
    fn command(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env_clear()
            .env("HOME", self.root.path().canonicalize().unwrap())
            .current_dir(self.root.path().canonicalize().unwrap())
            .args(args)
            .output()
            .unwrap()
    }
    fn call(&self, command: &str) -> Output {
        self.command(&[
            command,
            self.fixture.to_str().unwrap(),
            "two",
            "--mock-scenario",
            self.scenario.to_str().unwrap(),
            "--session-store",
            self.store.to_str().unwrap(),
        ])
    }
}

fn assert_synthetic_output(output: &Output, expected: Value) {
    assert!(
        output.status.success(),
        "status: {}; stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    let actual: Value = serde_json::from_slice(&output.stdout).expect("command emits JSON");
    assert!(
        actual == expected || actual.get("output") == Some(&expected),
        "unexpected output: {actual}"
    );
}

#[test]
fn call_step_mock() {
    let h = Harness::new();
    let output = h.call("call-step");
    assert_synthetic_output(&output, json!({"value": 2}));
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope.as_object().unwrap().len(), 3);
    assert!(envelope["sessionId"].is_string());
    assert!(envelope["status"].is_string());
    assert_eq!(envelope["output"], json!({"value": 2}));
}

#[test]
fn call_commands_reject_supervisor_mode() {
    let h = Harness::new();
    for command in ["call-step", "workflow-call"] {
        for flag in ["--supervisor-mode", "--supervisor-mode=true"] {
            let output = h.command(&[command, h.fixture.to_str().unwrap(), "two", flag]);
            assert_eq!(output.status.code(), Some(2), "{output:?}");
            assert!(
                String::from_utf8_lossy(&output.stderr)
                    .contains("--supervisor-mode is unavailable until P7-16e-B")
            );
        }
        let help = h.command(&[command, "--help"]);
        assert!(!String::from_utf8_lossy(&help.stdout).contains("--supervisor-mode"));
    }
}

#[test]
fn call_step_rejects_resume_with_mock_scenario() {
    let h = Harness::new();
    let output = h.command(&[
        "call-step",
        h.fixture.to_str().unwrap(),
        "two",
        "--mock-scenario",
        h.scenario.to_str().unwrap(),
        "--continue-session",
        "source-session",
    ]);
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains("agent resume cannot be combined with --mock-scenario")
    );
}

#[test]
fn call_step_unknown_continue_session_is_usage_error() {
    let h = Harness::new();
    let output = h.command(&[
        "call-step",
        h.fixture.to_str().unwrap(),
        "two",
        "--continue-session",
        "unknown-session",
        "--session-store",
        h.store.to_str().unwrap(),
    ]);
    assert_eq!(
        output.status.code(),
        Some(2),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stderr).contains("source session not found"));
}

#[test]
fn workflow_call_happy_path() {
    let h = Harness::new();
    let target = h.root.path().canonicalize().unwrap().join("target");
    std::fs::create_dir(&target).unwrap();
    std::fs::write(
        target.join("workflow.json"),
        r#"{"id":"target","nodes":[{"id":"two","kind":"agent"}],"steps":[{"id":"two","nodeId":"two"}]}"#,
    )
    .unwrap();
    let scenario = h
        .root
        .path()
        .canonicalize()
        .unwrap()
        .join("target-scenario.json");
    std::fs::write(
        &scenario,
        r#"{"mode":"strict","nodes":{"two":[{"output":{"value":2}}]}}"#,
    )
    .unwrap();
    let output = h.command(&[
        "workflow-call",
        h.fixture.to_str().unwrap(),
        target.to_str().unwrap(),
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--session-store",
        h.store.to_str().unwrap(),
    ]);
    assert_synthetic_output(&output, json!({"value": 2}));
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope.as_object().unwrap().len(), 3);
    assert!(envelope["sessionId"].is_string());
    assert!(envelope["status"].is_string());
    assert_eq!(envelope["output"], json!({"value": 2}));
    use noko_session::SnapshotLoader;
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&h.store).unwrap(),
    );
    let child = store
        .load_snapshot(
            &noko_session::SessionId::new(envelope["sessionId"].as_str().unwrap()).unwrap(),
        )
        .unwrap();
    let anchor_id = child.parent_session_id.unwrap();
    let anchor = store.load_snapshot(&anchor_id).unwrap();
    assert_eq!(anchor.workflow_id.as_str(), "simple");
    assert!(
        anchor
            .messages
            .iter()
            .any(|message| message.payload.get("_rielaCrossWorkflow").is_some())
    );
}

#[test]
fn workflow_call_unknown_caller_creates_no_session() {
    let h = Harness::new();
    let output = h.command(&[
        "workflow-call",
        "missing-caller",
        h.fixture.to_str().unwrap(),
        "--session-store",
        h.store.to_str().unwrap(),
    ]);
    assert_eq!(output.status.code(), Some(1));
    assert!(!h.store.exists());
}

#[test]
fn call_step_rejects_non_catalog_options() {
    let h = Harness::new();
    for flag in [
        "--config",
        "--env",
        "--sandbox",
        "--sandbox-options",
        "--container",
        "--container-options",
        "--container-image",
        "--output",
    ] {
        let output = h.command(&["call-step", h.fixture.to_str().unwrap(), "two", flag, "{}"]);
        assert_eq!(output.status.code(), Some(2), "{flag}: {output:?}");
    }
}

#[test]
fn rrun_synthetic_ref_is_not_resolvable() {
    let h = Harness::new();
    let output = h.command(&[
        "rrun",
        "noko/json-compose",
        "--config",
        r#"{"payload":{"value":42}}"#,
        "--output",
        "json",
        "--session-store",
        h.store.to_str().unwrap(),
    ]);
    assert!(output.status.success(), "{output:?}");
    let output = h.command(&[
        "run",
        "noko/json-compose",
        "--session-store",
        h.store.to_str().unwrap(),
    ]);
    assert!(!output.status.success(), "{output:?}");
}

#[test]
fn rrun_uses_local_execution() {
    let h = Harness::new();
    let output = h.command(&[
        "rrun",
        "noko/json-compose",
        "--config",
        r#"{"payload":{"value":42}}"#,
        "--env",
        r#"{"EXAMPLE":"value"}"#,
        "--output",
        "json",
    ]);
    assert_synthetic_output(&output, json!({"value": 42}));
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope.as_object().unwrap().len(), 3);
    assert!(envelope["sessionId"].is_string());
    assert!(envelope["status"].is_string());
    assert_eq!(envelope["output"], json!({"value": 42}));
}

#[test]
fn node_paths_match_catalog() {
    let h = Harness::new();
    let paths: Vec<_> = noko::cli::inventory::cli_inventory()
        .into_iter()
        .filter(|(path, _)| path.starts_with("noko node "))
        .collect();
    assert_eq!(paths.len(), 4);
    for (path, options) in paths {
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        args.push("--help");
        let output = h.command(&args);
        assert!(
            output.status.success(),
            "{path}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let help = String::from_utf8(output.stdout).unwrap();
        for option in options {
            assert!(help.contains(option), "{path}: missing {option}");
        }
    }
    for action in ["search", "list"] {
        let output = h.command(&["node", action, "--output", "json"]);
        assert!(output.status.success(), "{action}: {output:?}");
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        let ids: Vec<String> = serde_json::from_value(value["nodes"].clone()).unwrap();
        assert!(ids.iter().any(|id| id == "noko/json-compose"), "{ids:?}");
    }

    let table = h.command(&["node", "list", "--output", "table"]);
    assert!(table.status.success(), "{table:?}");
    let table = String::from_utf8(table.stdout).unwrap();
    assert!(
        table.lines().next().unwrap().contains("ACTION ID"),
        "{table}"
    );
    assert!(
        table
            .lines()
            .any(|line| line.contains("noko/json-compose") && line.contains("action")),
        "{table}"
    );

    let source = h.root.path().canonicalize().unwrap().join("fixture");
    std::fs::create_dir_all(source.join("bin")).unwrap();
    std::fs::write(source.join("bin/run"), "#!/bin/sh\nexit 0\n").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(
            source.join("bin/run"),
            std::fs::Permissions::from_mode(0o700),
        )
        .unwrap();
    }
    std::fs::write(
        source.join("noko-plugin.toml"),
        "id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[actions]]\nname='read'\nexecutable='bin/run'\nworkflow_ids=['noko/fixture-read']\n",
    )
    .unwrap();
    let installed = h.command(&[
        "node",
        "install",
        "fixture",
        "--scope",
        "project",
        "--source",
        source.to_str().unwrap(),
    ]);
    assert!(installed.status.success(), "{installed:?}");
    let listed = h.command(&["node", "list", "--scope", "project", "--output", "json"]);
    assert!(listed.status.success(), "{listed:?}");
    let value: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    let ids: Vec<String> = serde_json::from_value(value["nodes"].clone()).unwrap();
    assert!(ids.iter().any(|id| id == "noko/fixture-read"), "{ids:?}");
}

#[test]
fn builtin_standalone_node_run() {
    let h = Harness::new();
    let output = h.command(&[
        "node",
        "run",
        "noko/json-compose",
        "--config",
        r#"{"payload":{"value":7}}"#,
        "--output",
        "json",
    ]);
    assert_synthetic_output(&output, json!({"value": 7}));
}

#[test]
fn node_list_table_output() {
    let h = Harness::new();
    let output = h.command(&["node", "list", "--output", "table"]);
    assert!(output.status.success(), "{output:?}");
    let table = String::from_utf8(output.stdout).unwrap();
    assert!(table.lines().next().unwrap().contains("ACTION ID"));
    assert!(
        table
            .lines()
            .any(|line| line.contains("noko/json-compose") && line.contains("action"))
    );
}

#[test]
fn call_step_prompt_variant_selects_variant() {
    let h = Harness::new();
    let workflow = h.root.path().join("variant");
    std::fs::create_dir(&workflow).unwrap();
    std::fs::write(workflow.join("workflow.json"), r#"{"id":"variant","nodeRegistry":[{"id":"two","nodeFile":"node.json"}],"steps":[{"id":"two","nodeId":"two"}]}"#).unwrap();
    std::fs::write(workflow.join("node.json"), r#"{"nodeType":"agent","promptTemplate":null,"promptVariants":{"short":{"promptTemplate":"selected"}}}"#).unwrap();
    let scenario = h
        .root
        .path()
        .canonicalize()
        .unwrap()
        .join("variant-scenario.json");
    std::fs::write(
        &scenario,
        r#"{"mode":"strict","nodes":{"two":[{"output":{"value":2}}]}}"#,
    )
    .unwrap();
    // The base payload is invalid until the variant supplies a string prompt.
    // A mock response alone would not establish which payload reached validation.
    let baseline = h.command(&[
        "call-step",
        workflow.to_str().unwrap(),
        "two",
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--session-store",
        h.store.to_str().unwrap(),
    ]);
    assert!(!baseline.status.success(), "{baseline:?}");
    let result = h.command(&[
        "call-step",
        workflow.to_str().unwrap(),
        "two",
        "--prompt-variant",
        "short",
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--session-store",
        h.store.to_str().unwrap(),
    ]);
    assert_synthetic_output(&result, json!({"value":2}));
    let missing = h.command(&[
        "call-step",
        workflow.to_str().unwrap(),
        "two",
        "--prompt-variant",
        "missing",
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--session-store",
        h.store.to_str().unwrap(),
    ]);
    assert_eq!(missing.status.code(), Some(2), "{missing:?}");
}
