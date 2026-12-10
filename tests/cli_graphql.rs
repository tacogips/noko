use std::{
    collections::BTreeSet,
    path::Path,
    process::{Command, Output},
};

fn run(home: &Path, args: &[&str]) -> Output {
    let home = home.canonicalize().unwrap();
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &home)
        .current_dir(&home)
        .args(args)
        .output()
        .unwrap()
}

#[test]
fn graphql_schema_has_no_superseded_roots() {
    let home = tempfile::tempdir().unwrap();
    let output = run(home.path(), &["graphql", "schema"]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let sdl = String::from_utf8(output.stdout).unwrap();
    assert!(sdl.contains("type Query"));
    let mut in_root = false;
    let mut in_input = false;
    let mut argument_depth = 0_u32;
    for line in sdl.lines() {
        let line = line.trim();
        if line == "type Query {" || line == "type Mutation {" {
            in_root = true;
            continue;
        }
        if in_root && line == "}" {
            in_root = false;
        }
        if in_root {
            let field = line
                .split(['(', ':', ' '])
                .next()
                .unwrap_or_default()
                .to_ascii_lowercase();
            for forbidden in ["pairing", "worker", "bot", "ask", "remote"] {
                assert!(!field.starts_with(forbidden), "superseded root: {line}");
            }
        }
        if line.starts_with("input ") && line.ends_with('{') {
            in_input = true;
        } else if in_input && line == "}" {
            in_input = false;
        }
        if in_input {
            assert!(
                !line.starts_with("remote:"),
                "superseded input field: {line}"
            );
        }
        for token in line.split_inclusive(['(', ')']) {
            if argument_depth > 0 || token.ends_with('(') {
                for part in token.split(|c: char| !c.is_ascii_alphanumeric() && c != '_') {
                    assert_ne!(part, "remote", "superseded argument: {line}");
                }
            }
            if token.ends_with('(') {
                argument_depth += 1;
            } else if token.ends_with(')') {
                argument_depth = argument_depth.saturating_sub(1);
            }
        }
    }
}

#[test]
fn graphql_paths_match_catalog() {
    let home = tempfile::tempdir().unwrap();
    let entries: Vec<_> = noko::cli::inventory::cli_inventory()
        .into_iter()
        .filter(|(path, _)| path.starts_with("noko graphql ") || *path == "noko gql")
        .collect();
    let paths: BTreeSet<_> = entries.iter().map(|(path, _)| *path).collect();
    assert_eq!(
        paths,
        [
            "noko gql",
            "noko graphql schema",
            "noko graphql execute",
            "noko graphql document",
            "noko graphql session",
            "noko graphql inspect-session",
            "noko graphql workflow-session",
            "noko graphql session-progress",
            "noko graphql session-health",
            "noko graphql manager-session",
            "noko graphql send-manager-message",
            "noko graphql replay-communication",
            "noko graphql retry-communication-delivery",
            "noko graphql retry-communication",
        ]
        .into_iter()
        .collect()
    );
    for (path, options) in entries {
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        args.push("--help");
        let output = run(home.path(), &args);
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
}

#[test]
fn gql_alias_matches_graphql() {
    let home = tempfile::tempdir().unwrap();
    for args in [vec!["schema"], vec!["execute", "--query", "{ __typename }"]] {
        let mut graphql = vec!["graphql"];
        graphql.extend(&args);
        let mut gql = vec!["gql"];
        gql.extend(&args);
        let first = run(home.path(), &graphql);
        let second = run(home.path(), &gql);
        assert_eq!(first.status.code(), second.status.code());
        assert_eq!(first.stdout, second.stdout);
        assert_eq!(first.stderr, second.stderr);
        assert!(first.status.success());
    }
}

#[test]
fn graphql_execute_query_file_with_variables() {
    let home = tempfile::tempdir().unwrap();
    let query = home.path().join("query.graphql");
    std::fs::write(
        &query,
        "query Find($name: String!) { __type(name: $name) { name } }",
    )
    .unwrap();
    let output = run(
        home.path(),
        &[
            "graphql",
            "execute",
            "--query-file",
            query.to_str().unwrap(),
            "--operation-name",
            "Find",
            "--variables",
            r#"{"name":"String"}"#,
        ],
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let response: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(response["data"]["__type"]["name"], "String");
}

#[test]
fn graphql_execute_rejects_two_sources_exit_2() {
    let home = tempfile::tempdir().unwrap();
    for command in ["execute", "document"] {
        assert_eq!(
            run(home.path(), &["graphql", command]).status.code(),
            Some(2)
        );
        assert_eq!(
            run(
                home.path(),
                &[
                    "graphql",
                    command,
                    "--query",
                    "{ __typename }",
                    "--query-file",
                    "query.graphql"
                ]
            )
            .status
            .code(),
            Some(2)
        );
        let output = run(
            home.path(),
            &[
                "graphql",
                command,
                "--query",
                "{ __typename }",
                "--document",
                "{ __typename }",
            ],
        );
        assert_eq!(output.status.code(), Some(2));
        for variables in ["[]", "null", "invalid"] {
            let output = run(
                home.path(),
                &[
                    "graphql",
                    command,
                    "--query",
                    "{ __typename }",
                    "--variables",
                    variables,
                ],
            );
            assert_eq!(output.status.code(), Some(2), "{variables}");
        }
    }
}

#[test]
fn graphql_execute_errors_exit_1() {
    let home = tempfile::tempdir().unwrap();
    let output = run(
        home.path(),
        &["graphql", "execute", "--query", "{ noSuchField }"],
    );
    assert_eq!(output.status.code(), Some(1));
    let response: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(!response["errors"].as_array().unwrap().is_empty());
}

#[test]
fn graphql_execute_rejects_blank_bot_id() {
    let home = tempfile::tempdir().unwrap();
    let output = run(
        home.path(),
        &[
            "graphql",
            "execute",
            "--query",
            r#"mutation { executeWorkflow(input: {workflowName: "fixture", botId: "   "}) { status } }"#,
        ],
    );
    assert_eq!(output.status.code(), Some(1));
    let response: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        response["errors"][0]["extensions"]["code"],
        "INVALID_EXECUTION"
    );
}

#[test]
fn graphql_session_queries_read_local_store() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let store = root.join("sessions");
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    let scenario = fixture.join("scenario.json");
    let store = store.to_str().unwrap();
    let initial = run(
        &root,
        &[
            "run",
            fixture.to_str().unwrap(),
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--session-store",
            store,
        ],
    );
    assert!(
        initial.status.success(),
        "{}",
        String::from_utf8_lossy(&initial.stderr)
    );
    let listed = run(
        &root,
        &[
            "session",
            "list",
            "--session-store",
            store,
            "--output",
            "json",
        ],
    );
    assert!(listed.status.success());
    let sessions: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    let id = sessions[0]["sessionId"].as_str().unwrap();
    for command in [
        "session",
        "inspect-session",
        "workflow-session",
        "session-health",
        "session-progress",
    ] {
        let output = run(
            &root,
            &[
                "graphql",
                command,
                id,
                "--session-store",
                store,
                "--output",
                "json",
            ],
        );
        assert!(
            output.status.success(),
            "{command}: stdout={} stderr={}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(value["sessionId"], id, "{command}: {value}");
        for format in ["text", "jsonl"] {
            let rendered = run(
                &root,
                &[
                    "graphql",
                    command,
                    id,
                    "--session-store",
                    store,
                    "--output",
                    format,
                ],
            );
            assert!(
                rendered.status.success(),
                "{command} {format}: {}",
                String::from_utf8_lossy(&rendered.stderr)
            );
            let stdout = String::from_utf8(rendered.stdout).unwrap();
            if format == "jsonl" {
                assert_eq!(stdout.lines().count(), 1, "{command}: {stdout}");
                let line: serde_json::Value = serde_json::from_str(stdout.trim()).unwrap();
                assert_eq!(line["sessionId"], id, "{command}");
            } else {
                assert!(
                    stdout
                        .lines()
                        .any(|line| line == format!("sessionId: \"{id}\"")),
                    "{command}: {stdout}"
                );
                assert!(
                    stdout.lines().all(|line| line.contains(": ")),
                    "{command}: {stdout}"
                );
            }
        }
        let missing = run(
            &root,
            &[
                "graphql",
                command,
                "missing-session",
                "--session-store",
                store,
            ],
        );
        assert_eq!(missing.status.code(), Some(1), "{command}");
        let response: serde_json::Value = serde_json::from_slice(&missing.stdout).unwrap();
        assert_eq!(
            response["errors"][0]["extensions"]["code"],
            "SESSION_NOT_FOUND"
        );
    }
    let progress = run(
        &root,
        &[
            "graphql",
            "session-progress",
            id,
            "--include-children",
            "--session-store",
            store,
            "--output",
            "json",
        ],
    );
    assert!(
        progress.status.success(),
        "{}",
        String::from_utf8_lossy(&progress.stderr)
    );
}

#[test]
fn graphql_manager_commands_validate_arguments() {
    let home = tempfile::tempdir().unwrap();
    for command in [
        "manager-session",
        "send-manager-message",
        "replay-communication",
        "retry-communication-delivery",
        "retry-communication",
    ] {
        for alias in ["graphql", "gql"] {
            let output = run(home.path(), &[alias, command]);
            let compatible_failure = matches!(
                command,
                "send-manager-message" | "retry-communication" | "retry-communication-delivery"
            );
            assert_eq!(
                output.status.code(),
                Some(if compatible_failure { 1 } else { 2 }),
                "{alias} {command}"
            );
            if compatible_failure {
                let response: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
                assert_eq!(response["command"], command);
                assert_eq!(response["scope"], "graphql");
                assert_eq!(response["exitCode"], 1);
                assert!(response["error"].as_str().unwrap().contains("requires"));
                assert!(output.stderr.is_empty());
            }
        }
    }
    for alias in ["graphql", "gql"] {
        let output = run(
            home.path(),
            &[
                alias,
                "send-manager-message",
                "--workflow",
                "wf",
                "--execution",
                "missing",
                "--message",
                "hello",
            ],
        );
        assert_eq!(
            output.status.code(),
            Some(1),
            "{alias}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stderr).contains("SESSION_NOT_FOUND"));
    }
}

#[test]
fn gql_help_uses_invoked_alias() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec!["gql", "--help"],
        vec!["gql", "session", "--help"],
        vec!["gql", "manager-session", "--help"],
    ] {
        let output = run(home.path(), &args);
        assert!(output.status.success());
        assert!(
            String::from_utf8(output.stdout)
                .unwrap()
                .contains("Usage: noko gql ")
        );
    }
    let output = run(home.path(), &["gql", "manager-session", "--help"]);
    assert!(
        String::from_utf8(output.stdout)
            .unwrap()
            .contains("<manager-session-id>")
    );
}

#[test]
fn graphql_execute_runs_catalog_workflow() {
    let home = tempfile::tempdir().unwrap();
    let flow = home.path().join(".noko/workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(
        flow.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let output = run(
        home.path(),
        &[
            "graphql",
            "execute",
            "--query",
            r#"mutation { executeWorkflow(input: {workflowName: "fixture", maxSteps: 1}) { sessionId status exitCode } }"#,
        ],
    );
    assert!(
        output.status.success(),
        "stdout={} stderr={}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    let response: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(
        response["data"]["executeWorkflow"]["sessionId"].is_string(),
        "{response}"
    );
    assert_eq!(
        response["data"]["executeWorkflow"]["status"], "completed",
        "{response}"
    );
    assert_eq!(
        response["data"]["executeWorkflow"]["exitCode"], 0,
        "{response}"
    );
}

#[test]
fn graphql_manager_commands_read_and_requeue_owned_session() {
    use noko_session::{
        CommunicationId, MessageDeliveryKind, MessageLifecycleStatus, SessionId, SessionStatus,
        SessionStore, WorkflowMessage,
    };
    use noko_store_sqlite::{SqliteStore, manager_control::ManagerPublication, schema};
    use serde_json::json;

    for alias in ["graphql", "gql"] {
        for command in [
            "replay-communication",
            "retry-communication",
            "retry-communication-delivery",
        ] {
            let home = tempfile::tempdir().unwrap();
            let flow = home.path().join(".noko/workflows/fixture");
            std::fs::create_dir_all(&flow).unwrap();
            std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"one","kind":"projection"},{"id":"two","kind":"projection"}],"steps":[{"id":"one","nodeId":"one"},{"id":"two","nodeId":"two"}],"transitions":[{"fromStepId":"one","target":{"kind":"local","toStepId":"two"}}]}"#).unwrap();
            let launch = run(
                home.path(),
                &[
                    "graphql",
                    "execute",
                    "--query",
                    r#"mutation { executeWorkflow(input: {workflowName: "fixture", maxSteps: 1}) { sessionId status } }"#,
                ],
            );
            let launched: serde_json::Value = serde_json::from_slice(&launch.stdout).unwrap();
            let id = launched["data"]["executeWorkflow"]["sessionId"]
                .as_str()
                .unwrap();
            let store_path = home
                .path()
                .canonicalize()
                .unwrap()
                .join(".noko/nokoapp/sessions");
            let path = store_path.to_str().unwrap();
            let store = SqliteStore::from_database(schema::open(&store_path).unwrap());
            let session_id = SessionId::new(id).unwrap();
            let mut snapshot = store.load(&session_id).unwrap();
            snapshot.status = SessionStatus::Suspended;
            store.save(&snapshot).unwrap();
            let origin = snapshot.executions.last().unwrap();
            let message = WorkflowMessage {
                communication_id: CommunicationId::new("original").unwrap(),
                from_step_id: origin.step_id.clone(),
                to_step_id: snapshot.current_step_id.clone().unwrap(),
                source_step_execution_id: origin.execution_id.clone(),
                lifecycle_status: MessageLifecycleStatus::Delivered,
                delivery_kind: MessageDeliveryKind::Direct,
                payload: json!({"message":"seed"}),
                created_order: snapshot
                    .messages
                    .iter()
                    .map(|m| m.created_order)
                    .max()
                    .unwrap_or(0)
                    + 1,
                created_at: snapshot.updated_at,
                transition_condition: None,
            };
            store
                .publish_manager_message(&ManagerPublication {
                    owner: noko_workflow::LOCAL_OWNER,
                    workflow_id: "fixture",
                    expected: &snapshot,
                    operation: "send",
                    manager_session_id: Some("manager"),
                    idempotency_key: None,
                    request: &json!({"message":"seed"}),
                    message: &message,
                })
                .unwrap();
            let view = run(
                home.path(),
                &[alias, "manager-session", "manager", "--session-store", path],
            );
            assert!(
                view.status.success(),
                "{}",
                String::from_utf8_lossy(&view.stderr)
            );
            let value: serde_json::Value = serde_json::from_slice(&view.stdout).unwrap();
            assert!(value["session"].is_object());
            let missing = run(
                home.path(),
                &[alias, "manager-session", "missing", "--session-store", path],
            );
            assert_eq!(missing.status.code(), Some(1));
            assert!(String::from_utf8_lossy(&missing.stderr).contains("SESSION_NOT_FOUND:"));
            if command.starts_with("retry") {
                store
                    .record_manager_delivery_failure(
                        &session_id,
                        noko_workflow::LOCAL_OWNER,
                        "original",
                    )
                    .unwrap();
            }
            drop(store);
            let output = run(
                home.path(),
                &[
                    alias,
                    command,
                    "original",
                    "--workflow",
                    "fixture",
                    "--execution",
                    id,
                    "--session-store",
                    path,
                ],
            );
            assert!(
                output.status.success(),
                "{alias} {command}: {}",
                String::from_utf8_lossy(&output.stderr)
            );
            let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            let field = if command == "replay-communication" {
                "sourceCommunicationId"
            } else {
                "communicationId"
            };
            assert_eq!(value[field], "original");
        }
    }
}

#[test]
fn graphql_send_manager_message_wakes_launched_session() {
    use noko_session::{SessionId, SessionStatus, SessionStore};

    for alias in ["graphql", "gql"] {
        let home = tempfile::tempdir().unwrap();
        let flow = home.path().join(".noko/workflows/fixture");
        std::fs::create_dir_all(&flow).unwrap();
        std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"one","kind":"projection"},{"id":"two","kind":"projection"}],"steps":[{"id":"one","nodeId":"one"},{"id":"two","nodeId":"two"}],"transitions":[{"fromStepId":"one","target":{"kind":"local","toStepId":"two"}}]}"#).unwrap();
        let store_path = home
            .path()
            .canonicalize()
            .unwrap()
            .join(".noko/nokoapp/sessions");
        let path = store_path.to_str().unwrap();
        let launch = run(
            home.path(),
            &[
                "graphql",
                "execute",
                "--query",
                r#"mutation { executeWorkflow(input: {workflowName: "fixture", maxSteps: 1}) { sessionId status } }"#,
            ],
        );
        let launched: serde_json::Value = serde_json::from_slice(&launch.stdout)
            .unwrap_or_else(|error| panic!("{error}: {}", String::from_utf8_lossy(&launch.stderr)));
        let id = launched["data"]["executeWorkflow"]["sessionId"]
            .as_str()
            .unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&store_path).unwrap(),
        );
        let mut snapshot = store.load(&SessionId::new(id).unwrap()).unwrap();
        snapshot.status = SessionStatus::Suspended;
        store.save(&snapshot).unwrap();
        drop(store);
        let output = run(
            home.path(),
            &[
                alias,
                "send-manager-message",
                "--workflow",
                "fixture",
                "--execution",
                id,
                "--message",
                "hello",
                "--session-store",
                path,
            ],
        );
        assert!(
            output.status.success(),
            "{alias}: stdout={} stderr={}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert!(result["managerMessageId"].is_string(), "{result}");
    }
}
