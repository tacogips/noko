use noko_adapter::{workflow_plugin::WorkflowCommand, x_workflow::XWorkflowCommand};
use noko_session::{PluginAuthoredContext, PluginExecutionRequest};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

fn target(action: &str) -> AuthorizedPluginTarget {
    AuthorizedPluginTarget::ManifestAction {
        package_id: "x".into(),
        action_name: action.into(),
        version: "0.1.0".into(),
        integrity_digest: "digest".into(),
    }
}
fn request(input: Value) -> PluginExecutionRequest {
    PluginExecutionRequest {
        operation_id: "op".into(),
        input,
        attachments: vec![],
        cancel: CancellationToken::new(),
    }
}
fn project(
    action: &str,
    config: Value,
    input: Value,
) -> Result<noko_adapter::workflow_plugin::WorkflowCommandRequest, noko_session::AdapterError> {
    XWorkflowCommand.project(
        &target(action),
        &request(input),
        PluginAuthoredContext {
            version: Some("1"),
            config: config.as_object(),
        },
    )
}

#[test]
fn projects_fixed_commands_and_authored_configuration() {
    for (action, command, config) in [
        (
            "read",
            "sdk-query",
            json!({"operation":"accountMe", "arguments": {}}),
        ),
        (
            "collect",
            "collect",
            json!({"options":{"mode":"lookup"}, "context":{"key":"value"}}),
        ),
    ] {
        let projected = project(action, config.clone(), json!({})).unwrap();
        assert_eq!(
            projected.arguments,
            [command, "--json", "--timeout-ms", "30000", "--retry", "0"]
        );
        let result: Value = serde_json::from_slice(projected.stdin.as_ref().unwrap()).unwrap();
        assert_eq!(result["version"], "1");
        for (key, value) in config.as_object().unwrap() {
            assert_eq!(&result[key], value);
        }
    }
    let projected = project(
        "digest",
        json!({"operation":"no-digest-output"}),
        json!({"stepId":"synthetic","upstream":[]}),
    )
    .unwrap();
    assert_eq!(projected.arguments, ["digest", "--json"]);
    let input: Value = serde_json::from_slice(projected.stdin.as_ref().unwrap()).unwrap();
    assert_eq!(input["stepId"], "synthetic");
    assert_eq!(input["operation"], "no-digest-output");
}

#[test]
fn rejects_cross_tier_foreign_and_override_fields() {
    for (action, config, input) in [
        ("read", json!({"command":"writer"}), json!({})),
        (
            "read",
            json!({"operation":"accountMe"}),
            json!({"operation":"write"}),
        ),
        ("collect", json!({"options":{}, "env":{}}), json!({})),
        (
            "digest",
            json!({"operation":"no-digest-output","upstream":[]}),
            json!({}),
        ),
        (
            "digest",
            json!({"operation":"no-digest-output"}),
            json!({"workflowInput":{}}),
        ),
        ("digest", json!({"operation":"unknown"}), json!({})),
        ("write", json!({}), json!({})),
    ] {
        assert!(project(action, config, input).is_err(), "{action}");
    }
    let mut foreign = target("read");
    if let AuthorizedPluginTarget::ManifestAction { package_id, .. } = &mut foreign {
        *package_id = "other".into();
    }
    assert!(
        XWorkflowCommand
            .project(
                &foreign,
                &request(json!({})),
                PluginAuthoredContext::default()
            )
            .is_err()
    );
}

#[test]
fn bounds_input_and_preserves_exact_success_payload() {
    assert!(
        project(
            "collect",
            json!({"context":"x".repeat(8_000_000)}),
            json!({})
        )
        .is_err()
    );
    let output = br#"{"ok":true,"data":{"status":"no_digest","when":{"always":true}}}"#;
    assert_eq!(
        XWorkflowCommand.output(&target("digest"), output).unwrap(),
        json!({"status":"no_digest","when":{"always":true}})
    );
    assert_eq!(
        XWorkflowCommand
            .output(&target("read"), br#"{"data":null,"ok":true}"#)
            .unwrap(),
        json!({"xGateway":{"data":null}})
    );
}

#[test]
fn rejects_malformed_or_diagnostic_envelopes_opaquely() {
    for output in [
        r#"{"ok":false,"error":"sensitive"}"#,
        r#"{"ok":true,"data":{},"error":"sensitive"}"#,
        r#"{"ok":true,"ok":true,"data":{}}"#,
        r#"{"ok":true,"data":{}} {}"#,
        r#"{"ok":true}"#,
    ] {
        let error = XWorkflowCommand
            .output(&target("read"), output.as_bytes())
            .unwrap_err();
        assert!(!error.to_string().contains("sensitive"));
    }
    assert!(
        XWorkflowCommand
            .output(&target("read"), &vec![b' '; 8_000_001])
            .is_err()
    );
}

#[test]
fn validates_action_forms_and_nested_state_input() {
    for (action, config, input) in [
        ("read", json!({}), json!({})),
        (
            "read",
            json!({"operation":"accountMe", "queryTemplate":"query { accountMe }"}),
            json!({}),
        ),
        (
            "read",
            json!({"queryTemplate":"query { accountMe }", "arguments":{}}),
            json!({}),
        ),
        ("read", json!({"operation":42}), json!({})),
        (
            "read",
            json!({"version":"2", "operation":"accountMe"}),
            json!({}),
        ),
        ("collect", json!({"options":[]}), json!({})),
        (
            "digest",
            json!({"operation":"read-state"}),
            json!({"workflowInput":{"env":"bad"}}),
        ),
        (
            "digest",
            json!({"operation":"read-state"}),
            json!({"workflowInput":{"command":"bad"}}),
        ),
        (
            "digest",
            json!({"operation":"read-state"}),
            json!({"workflowInput":{"accountUsername":42}}),
        ),
        (
            "digest",
            json!({"operation":"persist-state", "stateFile":true}),
            json!({}),
        ),
        (
            "digest",
            json!({"operation":"persist-state"}),
            json!({"upstream":{}}),
        ),
    ] {
        assert!(project(action, config, input).is_err(), "{action}");
    }
    assert!(
        project(
            "read",
            json!({"queryTemplate":"query { accountMe }"}),
            json!({})
        )
        .is_ok()
    );
    assert!(
        project(
            "digest",
            json!({"operation":"read-state"}),
            json!({"workflowInput":{"accountUsername":"example", "stateBackend":"file"}})
        )
        .is_ok()
    );
}

#[test]
fn reader_input_uses_its_own_exact_eight_mib_limit() {
    let base = project(
        "read",
        json!({"operation":"accountMe", "arguments":{"padding":""}}),
        json!({}),
    )
    .unwrap();
    let padding = 8 * 1024 * 1024 - base.stdin.unwrap().len();
    let allowed = project(
        "read",
        json!({"operation":"accountMe", "arguments":{"padding":"x".repeat(padding)}}),
        json!({}),
    )
    .unwrap();
    assert_eq!(allowed.stdin.unwrap().len(), 8 * 1024 * 1024);
    assert!(
        project(
            "read",
            json!({"operation":"accountMe", "arguments":{"padding":"x".repeat(padding + 1)}}),
            json!({})
        )
        .is_err()
    );
    assert!(
        project(
            "digest",
            json!({"operation":"no-digest-output"}),
            json!({"upstream":["x".repeat(8_000_000)]})
        )
        .is_err()
    );
}

#[test]
fn valid_read_rejects_only_foreign_package_or_command_override() {
    let config = json!({"operation":"accountMe"});
    let input = request(json!({}));
    let authored = PluginAuthoredContext {
        version: Some("1"),
        config: config.as_object(),
    };
    let local = target("read");
    assert!(XWorkflowCommand.project(&local, &input, authored).is_ok());

    let mut foreign = local;
    if let AuthorizedPluginTarget::ManifestAction { package_id, .. } = &mut foreign {
        *package_id = "other".into();
    }
    assert!(
        XWorkflowCommand
            .project(&foreign, &input, authored)
            .is_err()
    );

    let override_config = json!({"operation":"accountMe", "command":"writer"});
    assert!(
        XWorkflowCommand
            .project(
                &target("read"),
                &input,
                PluginAuthoredContext {
                    version: Some("1"),
                    config: override_config.as_object(),
                },
            )
            .is_err()
    );
}

#[test]
fn collect_input_accepts_exact_limit_and_rejects_one_byte_more() {
    let options = json!({"mode":"lookup", "ids":["123"], "expectedAccount":"123", "expectedHandle":"example"});
    let base = project(
        "collect",
        json!({"options":options, "context":""}),
        json!({}),
    )
    .unwrap();
    let padding = 8_000_000 - base.stdin.unwrap().len();
    let allowed = project(
        "collect",
        json!({"options":options, "context":"x".repeat(padding)}),
        json!({}),
    )
    .unwrap();
    assert_eq!(allowed.stdin.unwrap().len(), 8_000_000);
    assert!(
        project(
            "collect",
            json!({"options":options, "context":"x".repeat(padding + 1)}),
            json!({}),
        )
        .is_err()
    );
}

#[test]
fn valid_output_accepts_exact_limit_and_rejects_one_byte_more() {
    let mut output = br#"{"ok":true,"data":{"status":"ok"}}"#.to_vec();
    output.resize(8_000_000, b' ');
    assert_eq!(
        XWorkflowCommand.output(&target("read"), &output).unwrap(),
        json!({"xGateway":{"data":{"status":"ok"}}})
    );
    output.push(b' ');
    assert!(XWorkflowCommand.output(&target("read"), &output).is_err());
}

#[test]
fn read_projection_is_passed_to_digest_with_graphql_extensions() {
    let graphql = json!({"data":{"followingTimeline":{"posts":[{"id":"42","createdAt":"2026-01-01T00:30:00Z"}]}},"extensions":{"usage":1}});
    let envelope = serde_json::to_vec(&json!({"ok":true,"data":graphql})).unwrap();
    let payload = XWorkflowCommand.output(&target("read"), &envelope).unwrap();
    assert_eq!(payload["xGateway"]["data"], graphql);
    let projected = project(
        "digest",
        json!({"operation":"normalize-fetched-posts"}),
        json!({"upstream":[{"output":{"payload":{"windowStartIso":"2026-01-01T00:00:00Z","requestedAt":"2026-01-01T01:00:00Z","maxPosts":5,"sinceId":"0"}}},{"output":{"payload":payload}}]}),
    ).unwrap();
    let input: Value = serde_json::from_slice(projected.stdin.as_ref().unwrap()).unwrap();
    assert_eq!(
        input["upstream"][1]["output"]["payload"]["xGateway"]["data"],
        graphql
    );
    if let Some(reader) = std::env::var_os("NOKO_X_WORKFLOW_TEST_READER") {
        use std::io::Write;
        use std::process::{Command, Stdio};

        let mut child = Command::new(reader)
            .args(["digest", "--json"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(projected.stdin.as_ref().unwrap())
            .unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success(), "reader failed");
        let result: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(result["ok"], true);
        assert_eq!(result["data"]["selectedPostCount"], 1);
        assert_eq!(result["data"]["maxFetchedPostId"], "42");
    }
}

#[test]
fn authored_state_file_cannot_be_redirected_by_runtime_input() {
    for operation in ["read-state", "persist-state"] {
        let authored = json!({"operation":operation,"stateFile":"primary.json"});
        assert!(
            project(
                "digest",
                authored.clone(),
                json!({"workflowInput":{"accountUsername":"example"}})
            )
            .is_ok()
        );
        assert!(
            project(
                "digest",
                authored.clone(),
                json!({"workflowInput":{"stateFile":"primary.json","stateBackend":"file"}})
            )
            .is_ok()
        );
        assert!(
            project(
                "digest",
                authored.clone(),
                json!({"workflowInput":{"stateFile":"","stateBackend":""}})
            )
            .is_ok()
        );
        assert!(
            project(
                "digest",
                json!({"operation":operation,"stateFile":"primary.json","stateBackend":"file"}),
                json!({"workflowInput":{"stateBackend":"kv"}})
            )
            .is_ok()
        );
        assert!(
            project(
                "digest",
                authored.clone(),
                json!({"workflowInput":{"stateFile":"alternate.json"}})
            )
            .is_err()
        );
        assert!(
            project(
                "digest",
                authored,
                json!({"workflowInput":{"stateBackend":"kv"}})
            )
            .is_err()
        );
        assert!(
            project(
                "digest",
                json!({"operation":operation}),
                json!({"workflowInput":{"stateFile":"runtime.json","accountUsername":"example"}})
            )
            .is_ok()
        );
        assert!(
            project(
                "digest",
                json!({"operation":operation}),
                json!({"workflowInput":{"stateBackend":"kv","stateScope":"scope"}})
            )
            .is_ok()
        );
    }
}
