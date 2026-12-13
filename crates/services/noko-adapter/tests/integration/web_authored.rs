use noko_adapter::{web_workflow::WebCollectCommand, workflow_plugin::WorkflowCommand};
use noko_session::{PluginAuthoredContext, PluginExecutionRequest};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

fn target(package: &str) -> AuthorizedPluginTarget {
    AuthorizedPluginTarget::ManifestAction {
        package_id: package.into(),
        action_name: "collect".into(),
        version: "0.1.0".into(),
        integrity_digest: "0".repeat(64),
    }
}

#[test]
fn authored_collector_uses_only_fixed_command_and_bounded_json() {
    let request = PluginExecutionRequest {
        operation_id: "synthetic".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let config = json!({"action":"collect", "options":{"kind":"feed", "url":"https://example.invalid/feed", "max_response_bytes":4096}, "context":{"fixture":true}});
    let authored = PluginAuthoredContext {
        version: Some("1"),
        config: config.as_object(),
    };
    let projected = WebCollectCommand
        .project(&target("web"), &request, authored)
        .unwrap();
    assert_eq!(projected.arguments, ["collect"]);
    assert_eq!(
        serde_json::from_slice::<Value>(&projected.stdin.unwrap()).unwrap(),
        config
    );
    assert!(
        WebCollectCommand
            .project(&target("foreign"), &request, authored)
            .is_err()
    );
    let injected = json!({"options":{"kind":"feed"}, "args":["--unsafe"]});
    assert!(
        WebCollectCommand
            .project(
                &target("web"),
                &request,
                PluginAuthoredContext {
                    version: Some("1"),
                    config: injected.as_object()
                }
            )
            .is_err()
    );
    let mut injected_request = request;
    injected_request.input = json!({"args":["--unsafe"]});
    assert!(
        WebCollectCommand
            .project(&target("web"), &injected_request, authored)
            .is_err()
    );
}
