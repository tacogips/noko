#[path = "support/short_socket.rs"]
mod short_socket;
use noko_session::{ReviewPublisher, SessionId, SessionStore};
use std::{fs, path::Path, process::Command};

fn run(root: &Path, args: &[&str]) -> std::process::Output {
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(root)
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    output
}

#[test]
fn loop_baseline_set_show_diff_and_regress_success() {
    let home = short_socket::home();
    let root = home.path().canonicalize().unwrap();
    let source = root.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(source.join("workflow.json"), r#"{"id":"review-workflow","nodeRegistry":[{"id":"review","nodeFile":"review.json"}],"steps":[{"id":"review","nodeId":"review"}],"loop":{"gates":[{"id":"review-gate","stepId":"review"}]}}"#).unwrap();
    fs::write(
        source.join("review.json"),
        r#"{"nodeType":"agent","model":"original"}"#,
    )
    .unwrap();
    let scenario = root.join("scenario.json");
    fs::write(
        &scenario,
        r#"{"mode":"strict","nodes":{"review":[{"output":{"decision":"approved"}}]}}"#,
    )
    .unwrap();
    run(
        &root,
        &[
            "workflow",
            "register",
            source.to_str().unwrap(),
            "--mutable",
        ],
    );
    let store_path = root.join(".noko/nokoapp/sessions");
    let mut ids = Vec::new();
    for _ in 0..2 {
        let output = run(
            &root,
            &[
                "workflow",
                "run",
                "review-workflow",
                "--from-registry",
                "--mock-scenario",
                scenario.to_str().unwrap(),
                "--output",
                "json",
            ],
        );
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        let id = SessionId::new(result["sessionId"].as_str().unwrap()).unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&store_path).unwrap(),
        );
        let snapshot = store.load(&id).unwrap();
        let execution = &snapshot.executions[0];
        let receipt = noko_session::AcceptedReviewReceipt {
            gate_id: "review-gate".into(),
            workflow_digest: noko_runner::runner::rerun::history::commitment(
                &snapshot.metadata["_nokoRecoveryWitness"]["definition"],
            ),
            output_digest: noko_runner::runner::rerun::history::commitment(
                execution.accepted_output.as_ref().unwrap(),
            ),
        };
        store
            .save_published_review(&snapshot, &execution.execution_id, &receipt)
            .unwrap();
        ids.push(id.to_string());
    }
    run(&root, &["loop", "baseline", "set", "--session", &ids[0]]);
    let shown = run(&root, &["loop", "baseline", "show"]);
    let value: serde_json::Value = serde_json::from_slice(&shown.stdout).unwrap();
    assert_eq!(value["session"], ids[0]);
    let diff = run(&root, &["loop", "diff", &ids[1]]);
    assert!(
        serde_json::from_slice::<serde_json::Value>(&diff.stdout)
            .unwrap()
            .is_array()
    );
    let regression = run(&root, &["loop", "regress"]);
    let result: serde_json::Value = serde_json::from_slice(&regression.stdout).unwrap();
    assert_eq!(result["regressed"], false);
}

#[test]
fn loop_promote_success() {
    let home = short_socket::home();
    let root = home.path().canonicalize().unwrap();
    let source = root.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(source.join("workflow.json"), serde_json::json!({
        "id":"review-workflow",
        "nodeRegistry":[{"id":"review","nodeFile":"review.json"}],
        "steps":[{"id":"review","nodeId":"review"}],
        "loop":{
            "evidence":{"required":true,"artifactRootPolicy":"runtime-owned"},
            "gates":[{"id":"review-gate","stepId":"review"}],
            "implementationPlan":{"required":true,"pathPattern":"plans/*.md"},
            "policies":{
                "mutation":{"allowedWriteRoots":["."],"scratchRoot":"scratch","commit":"deny","push":"deny"},
                "process":{"nestedNoko":"deny","nestedCodex":"deny","allowedBackends":["codex"]}
            }
        }
    }).to_string()).unwrap();
    fs::write(
        source.join("review.json"),
        r#"{"nodeType":"agent","model":"original"}"#,
    )
    .unwrap();
    run(
        &root,
        &[
            "workflow",
            "register",
            source.to_str().unwrap(),
            "--mutable",
        ],
    );
    let output = run(&root, &["loop", "promote", "review-workflow"]);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["ready"], true);
    assert!(value["issues"].as_array().unwrap().is_empty());
    let direct = run(&root, &["loop", "promote", source.to_str().unwrap()]);
    let direct_value: serde_json::Value = serde_json::from_slice(&direct.stdout).unwrap();
    assert_eq!(direct_value["ready"], true);
    assert!(direct_value["issues"].as_array().unwrap().is_empty());
}

#[test]
fn loop_recover_success() {
    let home = short_socket::home();
    let root = home.path().canonicalize().unwrap();
    let source = root.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(source.join("workflow.json"), serde_json::json!({
        "id":"recover-workflow",
        "nodes":[
            {"id":"one","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"value":1}}},
            {"id":"two","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"value":2}}}
        ],
        "steps":[{"id":"one","nodeId":"one"},{"id":"two","nodeId":"two"}],
        "transitions":[{"fromStepId":"one","target":{"kind":"local","toStepId":"two"}}]
    }).to_string()).unwrap();
    run(
        &root,
        &[
            "workflow",
            "register",
            source.to_str().unwrap(),
            "--mutable",
        ],
    );
    let initial = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .args([
            "workflow",
            "run",
            "recover-workflow",
            "--from-registry",
            "--max-steps",
            "1",
            "--output",
            "json",
        ])
        .output()
        .unwrap();
    assert!(!initial.status.success());
    let sessions = run(&root, &["session", "list", "--output", "json"]);
    let sessions: serde_json::Value = serde_json::from_slice(&sessions.stdout).unwrap();
    let id = sessions[0]["sessionId"].as_str().unwrap();
    let recovered = run(&root, &["loop", "recover", id, "--from-step", "one"]);
    let result: serde_json::Value = serde_json::from_slice(&recovered.stdout).unwrap();
    assert_eq!(result["accepted"], true);
}
