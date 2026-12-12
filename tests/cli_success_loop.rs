#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use noko_session::{ReviewPublisher, SessionId, SessionStore};
use std::fs;

fn run(env: &IsolatedNokoEnv, args: &[&str]) -> std::process::Output {
    let output = env.command().args(args).output().unwrap();
    assert!(
        output.status.success(),
        "{args:?}: stdout: {} stderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    output
}

#[test]
fn loop_baseline_set_show_diff_and_regress_success() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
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
    run(&env, &["workflow", "register", source.to_str().unwrap()]);
    let mut ids = Vec::new();
    for _ in 0..2 {
        let output = run(
            &env,
            &[
                "workflow",
                "run",
                "review-workflow",
                "--mock-scenario",
                scenario.to_str().unwrap(),
                "--output",
                "json",
            ],
        );
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        let id = SessionId::new(result["sessionId"].as_str().unwrap()).unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open_db_file(env.database_path()).unwrap(),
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
    run(&env, &["loop", "baseline", "set", "--session", &ids[0]]);
    let shown = run(&env, &["loop", "baseline", "show"]);
    let value: serde_json::Value = serde_json::from_slice(&shown.stdout).unwrap();
    assert_eq!(value["session"], ids[0]);
    let diff = run(&env, &["loop", "diff", &ids[1]]);
    assert!(
        serde_json::from_slice::<serde_json::Value>(&diff.stdout)
            .unwrap()
            .is_array()
    );
    let regression = run(&env, &["loop", "regress"]);
    let result: serde_json::Value = serde_json::from_slice(&regression.stdout).unwrap();
    assert_eq!(result["regressed"], false);
}

#[test]
fn loop_promote_success() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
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
    run(&env, &["workflow", "register", source.to_str().unwrap()]);
    let output = run(&env, &["loop", "promote", "review-workflow"]);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["ready"], true);
    assert!(value["issues"].as_array().unwrap().is_empty());
    let direct = env
        .command()
        .args(["loop", "promote", source.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(!direct.status.success());
    assert!(String::from_utf8_lossy(&direct.stderr).contains("unknown workflow"));
}

#[test]
fn loop_recover_success() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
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
    run(&env, &["workflow", "register", source.to_str().unwrap()]);
    let initial = env
        .command()
        .args([
            "workflow",
            "run",
            "recover-workflow",
            "--max-steps",
            "1",
            "--output",
            "json",
        ])
        .output()
        .unwrap();
    assert!(!initial.status.success());
    let sessions = run(&env, &["session", "list", "--output", "json"]);
    let sessions: serde_json::Value = serde_json::from_slice(&sessions.stdout).unwrap();
    let id = sessions[0]["sessionId"].as_str().unwrap();
    let recovered = run(&env, &["loop", "recover", id, "--from-step", "one"]);
    let result: serde_json::Value = serde_json::from_slice(&recovered.stdout).unwrap();
    assert_eq!(result["accepted"], true);
}
