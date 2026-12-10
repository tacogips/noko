use serde_json::{Value, json};
use std::process::Command;

fn invoke(args: &[&str]) -> (std::process::ExitStatus, String, String) {
    let home = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .current_dir(home.path())
        .args(args)
        .output()
        .unwrap();
    (
        output.status,
        String::from_utf8(output.stdout).unwrap(),
        String::from_utf8(output.stderr).unwrap(),
    )
}

#[test]
fn intent_errors_match_observed_cli_contract() {
    for (args, expected) in [
        (
            vec!["intent", "create", "--title", "synthetic"],
            json!({"command":"create","error":"Unknown option '--title'","exitCode":2,"scope":"intent"}),
        ),
        (
            vec!["intent", "list"],
            json!({"command":"list","error":"2 unexpected arguments: 'intent', 'list'","exitCode":2,"scope":"intent"}),
        ),
        (
            vec!["intent", "show", "parity-missing-intent"],
            json!({"command":"show","error":"3 unexpected arguments: 'intent', 'show', 'parity-missing-intent'","exitCode":2,"scope":"intent","target":"parity-missing-intent"}),
        ),
        (
            vec!["intent"],
            json!({"error":"Unexpected argument 'intent'","exitCode":2,"scope":"intent"}),
        ),
        (
            vec!["intent", "show", "item", "--unknown=synthetic-value"],
            json!({"command":"show","error":"Unknown option '--unknown'","exitCode":2,"scope":"intent","target":"item"}),
        ),
        (
            vec!["intent", "show", "--unknown", "item"],
            json!({"command":"show","error":"Unknown option '--unknown'","exitCode":2,"scope":"intent"}),
        ),
    ] {
        let (status, stdout, stderr) = invoke(&args);
        assert_eq!(status.code(), Some(2));
        assert!(stderr.is_empty());
        assert_eq!(serde_json::from_str::<Value>(&stdout).unwrap(), expected);
        assert!(!stdout.contains("synthetic-value"));
    }
}

#[test]
fn intent_rejects_retired_terminology_without_echoing_it() {
    let (status, stdout, stderr) = invoke(&["intent", "show", "gateway"]);
    assert_eq!(status.code(), Some(2));
    assert!(
        !format!("{stdout}{stderr}")
            .to_ascii_lowercase()
            .contains("gateway")
    );
}
