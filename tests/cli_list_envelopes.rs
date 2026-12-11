use std::process::Command;

#[test]
fn mesh_peer_list_json_envelopes_populated_rows() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let invoke = |args: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {output:?}");
        output
    };
    invoke(&[
        "mesh",
        "init",
        "--env-id",
        "local",
        "--role",
        "main",
        "--tailscale-socket",
        "/tmp/tailscaled.sock",
    ]);
    invoke(&[
        "mesh",
        "peer",
        "add",
        "remote",
        "--peer-id",
        "nodekey:abc",
        "--role",
        "sub",
        "--addr",
        "100.64.0.2:4444",
    ]);
    let output = invoke(&["mesh", "peer", "list", "--output", "json"]);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["peers"][0]["env_id"], "remote");
}

#[test]
fn plugin_search_json_envelopes_populated_results() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "search", "gmail", "--output", "json"])
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(
        value["plugins"]
            .as_array()
            .unwrap()
            .iter()
            .any(|id| id.as_str().is_some_and(|id| id.contains("gmail")))
    );
}

#[test]
fn instance_and_loop_list_json_use_named_envelopes() {
    let home = tempfile::tempdir().unwrap();
    let home = home.path().canonicalize().unwrap();
    for (family, key) in [("instance", "instances"), ("loop", "sessions")] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args([family, "list", "--output", "json"])
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(&home)
            .output()
            .unwrap();
        assert!(output.status.success(), "{family}: {output:?}");
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(value[key], serde_json::json!([]));
    }
}

#[test]
fn session_list_json_matches_riela_bare_array() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["session", "list", "--output", "json"])
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value, serde_json::json!([]));
}

#[test]
fn workflow_board_and_container_lists_use_named_envelopes() {
    let home = tempfile::tempdir().unwrap();
    let home = home.path().canonicalize().unwrap();
    for (args, key) in [
        (vec!["workflow", "list", "--output", "json"], "workflows"),
        (vec!["board", "list", "--output", "json"], "items"),
        (
            vec!["sandbox", "container", "list", "--output", "json"],
            "containers",
        ),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(&args)
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .current_dir(&home)
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {output:?}");
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert!(value[key].is_array(), "{args:?}: {value}");
    }
}

#[test]
fn container_list_json_envelopes_persisted_profile() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let invoke = |args: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {output:?}");
        output
    };
    invoke(&[
        "sandbox",
        "container",
        "register",
        "fixture",
        "--runtime",
        "apple-container",
        "--image",
        "example:1",
    ]);
    let output = invoke(&["sandbox", "container", "list", "--output", "json"]);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(
        value["containers"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row.to_string().contains("example:1")),
        "{value}"
    );
}

#[test]
fn workflow_definition_history_json_envelopes_versions() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let source = root.join("workflow-source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[]}"#,
    )
    .unwrap();
    let invoke = |args: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {output:?}");
        output
    };
    invoke(&[
        "workflow",
        "register",
        source.to_str().unwrap(),
        "--mutable",
    ]);
    invoke(&[
        "workflow",
        "definition",
        "update",
        "fixture",
        "--patch",
        r#"[{"op":"add","path":"/workflow.json/description","value":"edited"}]"#,
    ]);
    let output = invoke(&[
        "workflow",
        "definition",
        "history",
        "fixture",
        "--output",
        "json",
    ]);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let versions = value["versions"].as_array().unwrap();
    assert!(!versions.is_empty(), "{value}");
    assert!(versions.contains(&value["current"]), "{value}");
}

#[test]
fn package_list_json_uses_packages_envelope() {
    let home = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(home.path().join(".noko/workflow-packages")).unwrap();
    std::fs::create_dir_all(home.path().join(".noko/packages")).unwrap();
    std::fs::write(home.path().join(".noko/packages/.packages.lock"), "").unwrap();
    std::fs::write(
        home.path().join("noko-lock.json"),
        r#"{"lockfileVersion":1,"generatedBy":"noko","packages":{"fixture":{"name":"fixture","version":"1.2.3","kind":"workflow","source":{"kind":"local"}}}}"#,
    )
    .unwrap();
    for action in ["list", "status"] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["package", action, "--output", "json"])
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .current_dir(home.path())
            .output()
            .unwrap();
        assert!(output.status.success(), "{action}: {output:?}");
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(
            value,
            serde_json::json!({"packages": [{
                "name": "fixture",
                "version": "1.2.3",
                "kind": "workflow",
                "source": {"kind": "local"},
                "dependencies": [],
                "plugins": []
            }]})
        );
    }
}

#[test]
fn auth_users_json_envelopes_populated_rows() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let invoke = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .env("NOKO_WEB_AUTH_ROOT", &root)
            .env("NOKO_WEB_ORIGIN", "http://localhost:8787")
            .current_dir(&root)
            .output()
            .unwrap()
    };
    let empty = invoke(&["auth", "users"]);
    assert!(empty.status.success(), "{empty:?}");
    assert_eq!(empty.stdout, b"[\n\n]\n");
    let invited = invoke(&["auth", "invite", "alice"]);
    assert!(invited.status.success(), "{invited:?}");
    let default = invoke(&["auth", "users"]);
    assert!(default.status.success(), "{default:?}");
    let default_users: serde_json::Value = serde_json::from_slice(&default.stdout).unwrap();
    assert_eq!(default_users[0]["name"], "alice");
    let listed = invoke(&["auth", "users", "--output", "json"]);
    assert!(listed.status.success(), "{listed:?}");
    let value: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    assert_eq!(value["users"][0]["name"], "alice");
}

#[test]
fn loop_list_json_contains_populated_sessions() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let source = root.join("review-workflow");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        serde_json::json!({
            "id":"review-workflow",
            "nodeRegistry":[{"id":"review", "nodeFile":"review.json"}],
            "steps":[{"id":"review", "nodeId":"review"}],
            "loop":{"gates":[{"id":"review-gate", "stepId":"review"}]}
        })
        .to_string(),
    )
    .unwrap();
    std::fs::write(
        source.join("review.json"),
        r#"{"nodeType":"agent","model":"original"}"#,
    )
    .unwrap();
    let scenario = root.join("scenario.json");
    std::fs::write(
        &scenario,
        r#"{"mode":"strict","nodes":{"review":[{"output":{"decision":"rejected","blockingFindings":[{"id":"finding-1","severity":"high","message":"fixture finding"}]}}]}}"#,
    )
    .unwrap();
    let invoke = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap()
    };
    let registered = invoke(&[
        "workflow",
        "register",
        source.to_str().unwrap(),
        "--mutable",
    ]);
    assert!(registered.status.success(), "{registered:?}");
    let started = invoke(&[
        "workflow",
        "run",
        "review-workflow",
        "--from-registry",
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--output",
        "json",
    ]);
    assert!(started.status.success(), "{started:?}");
    let result: serde_json::Value = serde_json::from_slice(&started.stdout).unwrap();
    let id = result["sessionId"].as_str().unwrap();
    for action in ["list", "history"] {
        let listed = invoke(&["loop", action, "--output", "json"]);
        assert!(listed.status.success(), "{listed:?}");
        let result: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
        let row = result["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["sessionId"] == id)
            .unwrap();
        assert_eq!(row["workflowId"], "review-workflow");
        assert_eq!(row["sessionStatus"], "completed");
        assert_eq!(row["gateSummary"]["rejected"], 1);
        assert!(row["blockingFindingCount"].as_u64().unwrap() >= 1);
    }
    for (args, key) in [
        (vec!["session", "monitor", "--output", "json"], "sessions"),
        (
            vec!["session", "step-runs", id, "--output", "json"],
            "stepRuns",
        ),
    ] {
        let output = invoke(&args);
        assert!(output.status.success(), "{args:?}: {output:?}");
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert!(
            !value[key].as_array().unwrap().is_empty(),
            "{args:?}: {value}"
        );
    }
    let latest = invoke(&["session", "latest", "--output", "json"]);
    assert!(latest.status.success(), "{latest:?}");
    let latest: serde_json::Value = serde_json::from_slice(&latest.stdout).unwrap();
    assert_eq!(latest["sessionId"], id);
    let findings = invoke(&["loop", "findings", id]);
    assert!(findings.status.success(), "{findings:?}");
    let findings: serde_json::Value = serde_json::from_slice(&findings.stdout).unwrap();
    assert_eq!(findings["findings"][0]["id"], "finding-1");
}

#[test]
fn package_search_json_envelopes_populated_rows() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    std::fs::create_dir_all(root.join(".noko/workflow-packages")).unwrap();
    std::fs::create_dir(root.join("registry")).unwrap();
    std::fs::write(root.join(".noko/workflow-packages/registries.json"), r#"{"registries":[{"id":"local","url":"https://github.com/example/registry","localPath":"registry"}]}"#).unwrap();
    std::fs::write(
        root.join("registry/registry-index.json"),
        r#"{"packages":[{"name":"fixture","directory":"packages/fixture","version":"1.0.0"}]}"#,
    )
    .unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args([
            "package",
            "search",
            "fixture",
            "--registry",
            "local",
            "--output",
            "json",
        ])
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["packages"][0]["name"], "fixture");
    let listed = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["package", "registry", "list", "--output", "json"])
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .output()
        .unwrap();
    assert!(listed.status.success(), "{listed:?}");
    let value: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    assert_eq!(value["registries"][0]["id"], "local");
}

#[test]
fn package_registry_add_persists_registration_timestamps() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let invoke = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap()
    };
    let added = invoke(&[
        "package",
        "registry",
        "add",
        "synthetic",
        "--registry-url",
        "https://github.com/example/synthetic",
    ]);
    assert!(added.status.success(), "{added:?}");
    let listed = invoke(&["package", "registry", "list", "--output", "json"]);
    assert!(listed.status.success(), "{listed:?}");
    let value: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    let registry = &value["registries"][0];
    let registered = registry["registeredAt"].as_str().unwrap();
    chrono::DateTime::parse_from_rfc3339(registered).unwrap();
    assert_eq!(registry["updatedAt"], registered);
    let config: serde_json::Value = serde_json::from_slice(
        &std::fs::read(root.join(".noko/workflow-packages/registries.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(config["registries"][0]["registeredAt"], registered);
    assert_eq!(config["registries"][0]["updatedAt"], registered);
}

#[test]
fn search_json_envelopes_populated_results() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let note = root.join("note.md");
    std::fs::write(&note, "# distinctiveenvelopeneedle\n").unwrap();
    let invoke = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap()
    };
    let added = invoke(&[
        "knowledge",
        "add",
        "--library",
        "lib",
        "--notebook",
        "book",
        "--file",
        note.to_str().unwrap(),
    ]);
    assert!(added.status.success(), "{added:?}");
    let found = invoke(&["search", "distinctiveenvelopeneedle", "--output", "json"]);
    assert!(found.status.success(), "{found:?}");
    let value: serde_json::Value = serde_json::from_slice(&found.stdout).unwrap();
    assert!(!value["results"].as_array().unwrap().is_empty(), "{value}");
}

#[test]
fn memory_search_and_history_envelope_populated_rows() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let invoke = |args: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap();
        assert!(output.status.success(), "{output:?}");
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()
    };
    let related = invoke(&[
        "memory",
        "save",
        "m",
        "--workflow-id",
        "w",
        "--payload-json",
        "{\"value\":0}",
    ]);
    let related_id = related["recordId"].as_i64().unwrap().to_string();
    let saved = invoke(&[
        "memory",
        "save",
        "m",
        "--workflow-id",
        "w",
        "--payload-json",
        "{\"value\":1}",
        "--tag",
        "fixture-tag",
        "--related-id",
        &related_id,
    ]);
    let id = saved["recordId"].as_i64().unwrap().to_string();
    let search = invoke(&[
        "memory",
        "search",
        "m",
        "--workflow-id",
        "w",
        "--record-id",
        &id,
    ]);
    assert_eq!(search["records"].as_array().unwrap().len(), 1);
    for (operation, key) in [
        ("load", "records"),
        ("tags", "tags"),
        ("related-ids", "relatedIds"),
    ] {
        let value = invoke(&[
            "memory",
            operation,
            "m",
            "--workflow-id",
            "w",
            "--record-id",
            &id,
        ]);
        assert_eq!(value[key].as_array().unwrap().len(), 1, "{value}");
    }
    let history = invoke(&["memory", "history", "m", "--record-id", &id]);
    assert_eq!(history["versions"].as_array().unwrap().len(), 1);
}

#[test]
fn specialist_catalog_refresh_envelopes_populated_cards() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let workflow = root.join(".noko/workflows/flow");
    std::fs::create_dir_all(&workflow).unwrap();
    std::fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"example","description":"hello world","nodes":[]}"#,
    )
    .unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["specialist", "catalog-refresh", "--working-dir", "."])
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(
        value["cards"]
            .as_array()
            .unwrap()
            .iter()
            .any(|card| card["card"]["workflowId"] == "example")
    );
    let listed = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["specialist", "catalog", "--working-dir", "."])
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .output()
        .unwrap();
    assert!(listed.status.success(), "{listed:?}");
    let listed: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    assert_eq!(listed["cards"], value["cards"]);
}

#[test]
fn routine_provider_topic_board_and_workflow_envelopes_have_rows() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let invoke = |args: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {output:?}");
        output
    };
    invoke(&[
        "routine",
        "create",
        "--name",
        "Example",
        "--task",
        "Do work",
        "--workflow",
        "fixture",
        "--every",
        "1h",
    ]);
    invoke(&["provider", "save", "fixture", "--driver", "codex"]);
    invoke(&["topic", "create", "fixture"]);
    invoke(&[
        "board", "create", "--topic", "general", "--title", "fixture",
    ]);
    let source = root.join("workflow-source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[]}"#,
    )
    .unwrap();
    invoke(&[
        "workflow",
        "register",
        source.to_str().unwrap(),
        "--mutable",
    ]);
    for (args, key, needle) in [
        (
            vec!["routine", "list", "--output", "json"],
            "records",
            "Example",
        ),
        (
            vec!["provider", "list", "--output", "json"],
            "providers",
            "fixture",
        ),
        (
            vec!["topic", "list", "--output", "json"],
            "topics",
            "fixture",
        ),
        (
            vec!["board", "list", "--topic", "general", "--output", "json"],
            "items",
            "fixture",
        ),
        (
            vec!["board", "view", "topic:general", "--output", "json"],
            "lanes",
            "fixture",
        ),
        (
            vec!["workflow", "list", "--output", "json"],
            "workflows",
            "fixture",
        ),
    ] {
        let output = invoke(&args);
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert!(
            value[key]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row.to_string().contains(needle)),
            "{args:?}: {value}"
        );
    }
}

#[test]
fn session_reconcile_envelopes_populated_candidates() {
    use chrono::{TimeZone, Utc};
    use noko_session::{
        ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus, StepExecution,
    };
    use noko_store_sqlite::SqliteStore;
    use noko_workflow::model::{NodeId, StepId, WorkflowId};

    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let dir = root.join("sessions");
    std::fs::create_dir(&dir).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = SqliteStore::from_database(noko_store_sqlite::schema::open(&dir).unwrap());
    let id = SessionId::new("orphan").unwrap();
    let time = Utc.timestamp_opt(1, 0).unwrap();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("fixture").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: time,
        updated_at: time,
        executions: vec![StepExecution {
            execution_id: ExecutionId::new("step-attempt-1").unwrap(),
            step_id: StepId::new("step").unwrap(),
            node_id: NodeId::new("node").unwrap(),
            attempt: 1,
            status: ExecutionStatus::Running,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: serde_json::json!({}),
            accepted_output: None,
            output_digest: None,
            started_at: time,
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: serde_json::json!({"recentBackendEvents": [{"event": "fixture"}]}),
        }],
        messages: vec![],
        variables: serde_json::json!({}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
    };
    store
        .create_owned_snapshot(&snapshot, noko_workflow::LOCAL_OWNER, "fixture")
        .unwrap();
    drop(store);
    let logs = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["session", "logs", "orphan", "--session-store"])
        .arg(&dir)
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .output()
        .unwrap();
    assert!(logs.status.success(), "{logs:?}");
    let logs: serde_json::Value = serde_json::from_slice(&logs.stdout).unwrap();
    assert_eq!(logs["logs"][0][0]["event"], "fixture");
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["session", "reconcile", "--session-store"])
        .arg(&dir)
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["sessions"][0]["sessionId"], "orphan");
}

#[test]
fn package_list_without_a_store_is_an_empty_scope() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let run = |args: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {output:?}");
        String::from_utf8(output.stdout).unwrap()
    };
    assert_eq!(run(&["package", "list"]), "no packages found\n");
    for (args, scope) in [
        (&["package", "list", "--scope", "project"][..], "package"),
        (&["package", "list", "--all"], "package"),
        (
            &["workflow", "package", "list", "--scope", "user"],
            "workflow package",
        ),
    ] {
        let mut args = args.to_vec();
        args.extend(["--output", "json"]);
        let value: serde_json::Value = serde_json::from_str(&run(&args)).unwrap();
        assert_eq!(
            value,
            serde_json::json!({"command":"list","dryRun":false,"message":"no packages found","packages":[],"scope":scope})
        );
    }
    assert!(!root.join(".noko").exists(), "listing creates no store");
}
