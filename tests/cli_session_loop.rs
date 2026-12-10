use std::{
    path::Path,
    process::{Command, Output},
};

fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .current_dir(home)
        .args(args)
        .output()
        .unwrap()
}

#[test]
fn session_paths_match_catalog() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    let scenario = fixture.join("scenario.json");
    let initial = run(
        &root,
        &[
            "run",
            fixture.to_str().unwrap(),
            "--mock-scenario",
            scenario.to_str().unwrap(),
        ],
    );
    assert!(
        initial.status.success(),
        "{}",
        String::from_utf8_lossy(&initial.stderr)
    );
    let listed = run(&root, &["session", "list", "--output", "json"]);
    let sessions: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    let id = sessions[0]["sessionId"].as_str().unwrap();
    let mut failures = Vec::new();
    for (path, options) in noko::cli::inventory::cli_inventory()
        .into_iter()
        .filter(|(path, _)| path.starts_with("noko session ") || path.starts_with("noko loop "))
    {
        let args: Vec<_> = path.split_whitespace().skip(1).collect();
        let mut dispatch = args.clone();
        match path {
            "noko loop start" => dispatch.extend([
                fixture.to_str().unwrap(),
                "--mock-scenario",
                scenario.to_str().unwrap(),
            ]),
            "noko session rerun" => dispatch.extend([id, "first"]),
            "noko session status"
            | "noko session progress"
            | "noko session health"
            | "noko session export"
            | "noko session step-runs"
            | "noko session logs"
            | "noko session resume"
            | "noko session continue"
            | "noko session handover"
            | "noko loop status"
            | "noko loop evidence"
            | "noko loop gates"
            | "noko loop recover"
            | "noko loop findings"
            | "noko loop diff" => dispatch.push(id),
            "noko loop baseline set" => dispatch.extend(["--session", id]),
            "noko loop promote" | "noko loop history" => dispatch.push("simple"),
            _ => {}
        }
        let dispatched = run(&root, &dispatch);
        let expected = match path {
            "noko loop gates"
            | "noko loop recover"
            | "noko loop diff"
            | "noko loop promote"
            | "noko loop baseline set"
            | "noko loop baseline show"
            | "noko session handover"
            | "noko session rerun" => 1,
            "noko loop regress" => 4,
            _ => 0,
        };
        assert_eq!(
            dispatched.status.code(),
            Some(expected),
            "{path}: {}",
            String::from_utf8_lossy(&dispatched.stderr)
        );
        let stderr = String::from_utf8_lossy(&dispatched.stderr);
        if stderr.contains("not yet available")
            || stderr.contains("classification is not available")
        {
            failures.push(format!("{path}: {stderr}"));
        }
        let mut help_args = args;
        help_args.push("--help");
        let output = run(&root, &help_args);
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
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn loop_start_rejects_endpoint() {
    let home = tempfile::tempdir().unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    for name in ["endpoint", "remote", "bot"] {
        for attached in [false, true] {
            let option = if attached {
                format!("--{name}=example")
            } else {
                format!("--{name}")
            };
            let mut args = vec!["loop", "start", fixture.to_str().unwrap(), option.as_str()];
            if !attached {
                args.push("example");
            }
            let output = run(home.path(), &args);
            assert_eq!(output.status.code(), Some(2), "{option}");
            assert!(String::from_utf8_lossy(&output.stderr).contains(&format!("--{name}")));
        }
    }
}

#[test]
fn session_list_after_run() {
    let home = tempfile::tempdir().unwrap();
    let store = home.path().canonicalize().unwrap().join("sessions");
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(home.path().canonicalize().unwrap())
        .arg("run")
        .arg(&fixture)
        .arg("--mock-scenario")
        .arg(fixture.join("scenario.json"))
        .arg("--session-store")
        .arg(&store)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let output = run(
        home.path(),
        &[
            "session",
            "list",
            "--session-store",
            store.to_str().unwrap(),
            "--output",
            "json",
        ],
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let sessions: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(sessions.as_array().unwrap().len(), 1);
}

#[test]
fn loop_no_evidence_exit_4() {
    let home = tempfile::tempdir().unwrap();
    let home = home.path().canonicalize().unwrap();
    let output = run(&home, &["loop", "regress"]);
    assert_eq!(
        output.status.code(),
        Some(4),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn registered_gate_fixture(root: &Path, gates: bool) -> String {
    registered_gate_fixture_with_decision(root, gates, "rejected")
}

#[test]
fn loop_list_json_envelopes_populated_rows() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let id = registered_gate_fixture(&root, true);
    let default_store = root.join(".noko/nokoapp/sessions");
    if default_store.exists() {
        std::fs::remove_dir(&default_store).unwrap();
    }
    std::fs::rename(root.join("sessions"), default_store).unwrap();
    let output = run(&root, &["loop", "list", "--output", "json"]);
    assert!(output.status.success(), "{output:?}");
    let envelope: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(
        envelope["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row.to_string().contains(&id))
    );
}

fn registered_gate_fixture_with_decision(root: &Path, gates: bool, decision: &str) -> String {
    let source = root.join("review-workflow");
    std::fs::create_dir(&source).unwrap();
    let mut definition = serde_json::json!({
        "id": "review-workflow",
        "nodeRegistry": [{"id":"review", "nodeFile":"review.json"}],
        "steps": [{"id":"review", "nodeId":"review"}]
    });
    if gates {
        definition["loop"] = serde_json::json!({"gates":[{"id":"review-gate","stepId":"review"}]});
    }
    std::fs::write(source.join("workflow.json"), definition.to_string()).unwrap();
    std::fs::write(
        source.join("review.json"),
        r#"{"nodeType":"agent","model":"original"}"#,
    )
    .unwrap();
    let scenario = root.join("scenario.json");
    std::fs::write(
        &scenario,
        serde_json::json!({
            "mode":"strict", "nodes":{"review":[{"output":{"decision":decision}}]}
        })
        .to_string(),
    )
    .unwrap();
    let registered = run(
        root,
        &[
            "workflow",
            "register",
            source.to_str().unwrap(),
            "--mutable",
        ],
    );
    assert!(
        registered.status.success(),
        "{}",
        String::from_utf8_lossy(&registered.stderr)
    );
    let started = run(
        root,
        &[
            "workflow",
            "run",
            "review-workflow",
            "--from-registry",
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--session-store",
            root.join("sessions").to_str().unwrap(),
            "--output",
            "json",
        ],
    );
    assert!(
        started.status.success(),
        "{}",
        String::from_utf8_lossy(&started.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&started.stdout).unwrap();
    result["sessionId"].as_str().unwrap().to_owned()
}

#[test]
fn loop_gates_without_authored_gates_exit_4() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let id = registered_gate_fixture(&root, false);
    let gates = run(
        &root,
        &[
            "loop",
            "gates",
            &id,
            "--check",
            "--session-store",
            root.join("sessions").to_str().unwrap(),
        ],
    );
    assert_eq!(
        gates.status.code(),
        Some(4),
        "{}",
        String::from_utf8_lossy(&gates.stderr)
    );
}

#[test]
fn loop_gate_exit_3() {
    use noko_session::{ReviewPublisher, SessionId, SessionStore};
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let id = SessionId::new(registered_gate_fixture(&root, true)).unwrap();
    let store_path = root.join("sessions");
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&store_path).unwrap(),
    );
    let snapshot = store.load(&id).unwrap();
    let execution = &snapshot.executions[0];
    let output = execution.accepted_output.as_ref().unwrap();
    assert_eq!(output["decision"], "rejected");
    let definition = &snapshot.metadata["_nokoRecoveryWitness"]["definition"];
    let receipt = noko_session::AcceptedReviewReceipt {
        gate_id: "review-gate".into(),
        workflow_digest: noko_runner::runner::rerun::history::commitment(definition),
        output_digest: noko_runner::runner::rerun::history::commitment(output),
    };
    store
        .save_published_review(&snapshot, &execution.execution_id, &receipt)
        .unwrap();
    assert_eq!(
        store.review_receipt(&id, &execution.execution_id).unwrap(),
        Some(receipt)
    );
    drop(store);
    let gates = run(
        &root,
        &[
            "loop",
            "gates",
            id.as_str(),
            "--check",
            "--session-store",
            store_path.to_str().unwrap(),
        ],
    );
    assert_eq!(
        gates.status.code(),
        Some(3),
        "{}",
        String::from_utf8_lossy(&gates.stderr)
    );
}

#[test]
fn loop_status_direct_run_without_registry_pin() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    let store = root.join("sessions");
    let started = run(
        &root,
        &[
            "run",
            fixture.to_str().unwrap(),
            "--mock-scenario",
            fixture.join("scenario.json").to_str().unwrap(),
            "--session-store",
            store.to_str().unwrap(),
            "--output",
            "json",
        ],
    );
    assert!(
        started.status.success(),
        "{}",
        String::from_utf8_lossy(&started.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&started.stdout).unwrap();
    let id = result["sessionId"].as_str().unwrap();
    for action in ["status", "evidence"] {
        let output = run(
            &root,
            &[
                "loop",
                action,
                id,
                "--session-store",
                store.to_str().unwrap(),
            ],
        );
        assert!(
            output.status.success(),
            "{action}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        if action == "status" {
            assert_eq!(value["sessionId"], id);
        } else {
            assert!(value.is_object());
        }
    }
    let gates = run(
        &root,
        &[
            "loop",
            "gates",
            id,
            "--check",
            "--session-store",
            store.to_str().unwrap(),
        ],
    );
    assert_eq!(
        gates.status.code(),
        Some(1),
        "{}",
        String::from_utf8_lossy(&gates.stderr)
    );
    let pending: serde_json::Value = serde_json::from_slice(&gates.stdout).unwrap();
    assert_eq!(pending["status"], "pending");
}

#[test]
fn loop_gates_with_missing_decision_are_pending() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let id = registered_gate_fixture_with_decision(&root, true, "approved");
    // The runner may publish a receipt during execution; remove it to model an
    // authored gate whose decision has not yet been published.
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root.join("sessions")).unwrap(),
    );
    store
        .transaction(|tx| {
            tx.connection()
                .execute(
                    "DELETE FROM workflow_review_receipts WHERE session_id = ?1",
                    [&id],
                )
                .map_err(|error| noko_session::StoreError::Backend(error.to_string()))?;
            Ok(())
        })
        .unwrap();
    use noko_session::{SessionId, SessionStore};
    let session = SessionId::new(&id).unwrap();
    let snapshot = store.load(&session).unwrap();
    for execution in &snapshot.executions {
        assert!(
            store
                .review_receipt(&session, &execution.execution_id)
                .unwrap()
                .is_none()
        );
    }
    drop(store);
    let output = run(
        &root,
        &[
            "loop",
            "gates",
            &id,
            "--check",
            "--session-store",
            root.join("sessions").to_str().unwrap(),
        ],
    );
    assert_eq!(output.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&output.stderr).contains("gate decisions pending"));
}

#[test]
fn workflow_run_accepts_catalog_overrides() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    registered_gate_fixture(&root, false);
    for prefix in [["workflow", "run"], ["loop", "start"]] {
        let output = run(
            &root,
            &[
                prefix[0],
                prefix[1],
                "review-workflow",
                "--from-registry",
                "--max-loop-iterations",
                "7",
                "--mock-scenario",
                root.join("scenario.json").to_str().unwrap(),
                "--session-store",
                root.join("sessions").to_str().unwrap(),
                "--output",
                "json",
            ],
        );
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        let id = result["sessionId"].as_str().unwrap();
        use noko_session::{SessionId, SessionStore};
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&root.join("sessions")).unwrap(),
        );
        let snapshot = store.load(&SessionId::new(id).unwrap()).unwrap();
        assert_eq!(
            snapshot.metadata["_nokoRecoveryWitness"]["maxLoopIterations"],
            7
        );
        drop(store);
        let output = run(
            &root,
            &[
                prefix[0],
                prefix[1],
                "review-workflow",
                "--from-registry",
                "--instance-scope",
                "project",
                "--save-instance",
                "example",
                "--mock-scenario",
                root.join("scenario.json").to_str().unwrap(),
                "--session-store",
                root.join("sessions").to_str().unwrap(),
            ],
        );
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(root.join(".noko/instances/example.json").is_file());
        for (flag, value) in [
            ("--supervisor-mode", None),
            ("--no-supervisor-mode", None),
            ("--runtime-environment-file", Some("environment.json")),
        ] {
            let mut args = vec![prefix[0], prefix[1], "review-workflow", flag];
            if let Some(value) = value {
                args.push(value);
            }
            let output = run(&root, &args);
            let stderr = String::from_utf8_lossy(&output.stderr);
            assert_eq!(output.status.code(), Some(2), "{flag}: {stderr}");
            assert!(
                stderr.contains(flag) && stderr.contains("unknown"),
                "{flag}: {stderr}"
            );
        }
    }
}

#[test]
fn workflow_run_applies_runner_overrides() {
    use noko_session::{SessionId, SessionStore};
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    registered_gate_fixture(&root, false);
    let scenario = root.join("scenario.json");
    let store_path = root.join("sessions");
    for prefix in [["workflow", "run"], ["loop", "start"]] {
        let output = run(
            &root,
            &[
                prefix[0],
                prefix[1],
                "review-workflow",
                "--from-registry",
                "--mock-scenario",
                scenario.to_str().unwrap(),
                "--session-store",
                store_path.to_str().unwrap(),
                "--output",
                "json",
                "--node-patch",
                r#"{"review":{"model":"patched"}}"#,
                "--max-concurrency",
                "2",
                "--disable-default-loop-guard",
            ],
        );
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        let id = SessionId::new(result["sessionId"].as_str().unwrap()).unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&store_path).unwrap(),
        );
        let snapshot = store.load(&id).unwrap();
        let witness = &snapshot.metadata["_nokoRecoveryWitness"];
        assert_eq!(
            witness["launchOverrides"]["nodePatch"]["review"]["model"],
            "patched"
        );
        assert_eq!(witness["payloads"]["review"]["model"], "patched");
        assert_eq!(witness["launchOverrides"]["maxConcurrency"], 2);
        assert_eq!(witness["maxSteps"], 1_000_000);
    }
}

#[test]
fn run_and_status_expose_riela_session_id_alias() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    let scenario = fixture.join("scenario.json");
    let output = run(
        &root,
        &[
            "run",
            fixture.to_str().unwrap(),
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--output",
            "json",
        ],
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let id = result["sessionId"].as_str().unwrap();
    assert_eq!(result["session"]["sessionId"], id);
    let output = run(&root, &["session", "status", id, "--output", "json"]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let status: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(status["sessionId"], id);
    assert_eq!(status["session"]["sessionId"], id);
}

#[test]
fn run_accepts_riela_node_keyed_scenario() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    let scenario = root.join("riela-scenario.json");
    std::fs::write(&scenario, r#"{"one":{"provider":"scenario-mock","model":"synthetic","when":{"always":true},"payload":{"value":1}},"two":{"provider":"scenario-mock","model":"synthetic","when":{"always":true},"payload":{"value":42}}}"#).unwrap();
    let output = run(
        &root,
        &[
            "run",
            fixture.to_str().unwrap(),
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--output",
            "json",
        ],
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["rootOutput"]["value"], 42);
}
