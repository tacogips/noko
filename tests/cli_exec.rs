#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    process::Output,
};

struct Harness {
    root: tempfile::TempDir,
    env: IsolatedNokoEnv,
    scenario: PathBuf,
    store: PathBuf,
}

impl Harness {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let env = IsolatedNokoEnv::new();
        let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
        env.register_workflow_path(&fixture);
        let scenario = root.path().canonicalize().unwrap().join("scenario.json");
        std::fs::write(&scenario, r#"{"mode":"strict","nodes":{"one":[{"error":"unselected step executed"}],"two":[{"output":{"value":2}}]}}"#).unwrap();
        let store = env.database_path().to_path_buf();
        Self {
            root,
            env,
            scenario,
            store,
        }
    }
    fn command(&self, args: &[&str]) -> Output {
        self.env
            .command()
            .current_dir(self.root.path().canonicalize().unwrap())
            .args(args)
            .output()
            .unwrap()
    }
    fn call(&self, command: &str) -> Output {
        self.command(&[
            command,
            "simple",
            "two",
            "--mock-scenario",
            self.scenario.to_str().unwrap(),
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
            let output = h.command(&[command, "simple", "two", flag]);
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
        "simple",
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
        "simple",
        "two",
        "--continue-session",
        "unknown-session",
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
    h.env.register_workflow_path(&target);
    let output = h.command(&[
        "workflow-call",
        "simple",
        "target",
        "--mock-scenario",
        scenario.to_str().unwrap(),
    ]);
    assert_synthetic_output(&output, json!({"value": 2}));
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope.as_object().unwrap().len(), 3);
    assert!(envelope["sessionId"].is_string());
    assert!(envelope["status"].is_string());
    assert_eq!(envelope["output"], json!({"value": 2}));
    use noko_session::SnapshotLoader;
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open_db_file(&h.store).unwrap(),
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
    let output = h.command(&["workflow-call", "missing-caller", "simple"]);
    assert_eq!(output.status.code(), Some(1));
    let list = h.command(&["session", "list", "--output", "json"]);
    assert!(list.status.success(), "{list:?}");
    let sessions: Value = serde_json::from_slice(&list.stdout).unwrap();
    assert!(sessions.as_array().unwrap().is_empty());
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
        let output = h.command(&["call-step", "simple", "two", flag, "{}"]);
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
    ]);
    assert!(output.status.success(), "{output:?}");
    let output = h.command(&["run", "noko/json-compose"]);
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
    // Admission rejects an invalid base payload before any variant can be selected.
    let baseline = h.command(&["workflow", "register", workflow.to_str().unwrap()]);
    assert!(!baseline.status.success(), "{baseline:?}");
    std::fs::write(workflow.join("node.json"), r#"{"nodeType":"agent","executionBackend":"codex-agent","promptTemplate":"base-prompt-marker","promptVariants":{"short":{"promptTemplate":"selected-prompt-marker"}}}"#).unwrap();
    h.env.register_workflow_path(&workflow);
    use std::os::unix::fs::PermissionsExt;
    let agent = h.root.path().join("fake-codex");
    let turn_file = h.root.path().join("agent-turn");
    std::fs::write(&agent, r#"#!/bin/sh
IFS= read -r init || exit 10
printf '%s\n' '{"id":0,"result":{}}'
IFS= read -r initialized || exit 11
IFS= read -r thread || exit 12
printf '%s\n' '{"id":1,"result":{"thread":{"id":"thread-1"}}}'
IFS= read -r turn || exit 13
printf '%s\n' "$turn" > "$TURN_FILE"
printf '%s\n' '{"id":2,"result":{"turn":{"id":"turn-1"}}}'
printf '%s\n' '{"method":"item/completed","params":{"threadId":"thread-1","turnId":"turn-1","item":{"id":"m1","type":"agentMessage","text":"{\"value\":2}"}}}'
printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}'
IFS= read -r shutdown || :
"#).unwrap();
    std::fs::set_permissions(&agent, std::fs::Permissions::from_mode(0o755)).unwrap();
    let result = h
        .env
        .command()
        .current_dir(h.root.path())
        .env("NOKO_CODEX_AGENT_EXECUTABLE", &agent)
        .env("TURN_FILE", &turn_file)
        .args(["call-step", "variant", "two", "--prompt-variant", "short"])
        .output()
        .unwrap();
    assert!(result.status.success(), "{result:?}");
    let response: serde_json::Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(response["status"], "completed");
    let output: serde_json::Value =
        serde_json::from_str(response["output"]["text"].as_str().unwrap()).unwrap();
    assert_eq!(output, json!({"value": 2}));
    let turn = std::fs::read_to_string(&turn_file).unwrap();
    assert!(turn.contains("selected-prompt-marker"), "{turn}");
    assert!(!turn.contains("base-prompt-marker"), "{turn}");
    let missing = h.command(&[
        "call-step",
        "variant",
        "two",
        "--prompt-variant",
        "missing",
        "--mock-scenario",
        scenario.to_str().unwrap(),
    ]);
    assert_eq!(missing.status.code(), Some(2), "{missing:?}");
}
