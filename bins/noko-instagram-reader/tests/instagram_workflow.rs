use noko_adapter::{
    instagram_workflow::InstagramWorkflowCommand, workflow_plugin::WorkflowCommand,
};
use noko_session::{PluginAuthoredContext, PluginExecutionRequest};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

fn target(action: &str) -> AuthorizedPluginTarget {
    AuthorizedPluginTarget::ManifestAction {
        package_id: "instagram".into(),
        action_name: action.into(),
        version: "0.1.0".into(),
        integrity_digest: "fixture".into(),
    }
}
fn request(input: Value) -> PluginExecutionRequest {
    PluginExecutionRequest {
        operation_id: "fixture".into(),
        input,
        attachments: vec![],
        cancel: CancellationToken::new(),
    }
}
fn project(
    action: &str,
    config: &Value,
    input: Value,
) -> Result<noko_adapter::workflow_plugin::WorkflowCommandRequest, noko_session::AdapterError> {
    InstagramWorkflowCommand.project(
        &target(action),
        &request(input),
        PluginAuthoredContext {
            version: Some("1"),
            config: config.as_object(),
        },
    )
}
#[test]
fn translates_validated_reads_and_filters_auth_fields() {
    let config = json!({"operation":"media.list"});
    let result = project("read", &config, json!({"account-id":"fixture-account","limit":"2","after":"fixture_A=-","access_token":"synthetic-secret","unrelated":"ignored"})).unwrap();
    assert_eq!(
        result.arguments,
        [
            "media",
            "list",
            "--account-id",
            "fixture-account",
            "--after",
            "fixture_A=-",
            "--limit",
            "2"
        ]
    );
    assert!(result.stdin.is_none());
    let options = [
        ("account-id".to_owned(), "fixture-account".to_owned()),
        ("after".to_owned(), "fixture_A=-".to_owned()),
        ("limit".to_owned(), "2".to_owned()),
    ]
    .into_iter()
    .collect();
    let plan = noko_plugin_instagram_read::operations::plan_operation(
        &result.arguments[..2],
        &options,
        None,
    )
    .unwrap();
    assert_eq!(
        plan.path,
        "fixture-account/media?fields=id%2Ccaption%2Cmedia_type%2Cmedia_product_type%2Cmedia_url%2Cpermalink%2Ctimestamp%2Cusername&limit=2&after=fixture_A%3D-"
    );
    for (action, config, input) in [
        ("write", json!({"operation":"media.list"}), json!({})),
        (
            "read",
            json!({"operation":"media.list", "config":"bad"}),
            json!({}),
        ),
    ] {
        assert!(project(action, &config, input).is_err());
    }
    for (operation, input) in [
        ("publish.create", json!({})),
        ("media.list", json!({"account-id":"bad/path"})),
        ("media.list", json!({"after":"bad/path"})),
    ] {
        let projected = project("read", &json!({"operation":operation}), input).unwrap();
        let command: Vec<String> = operation.split('.').map(str::to_owned).collect();
        let options = projected.arguments[command.len()..]
            .as_chunks::<2>()
            .0
            .iter()
            .map(|pair| (pair[0].trim_start_matches("--").to_owned(), pair[1].clone()))
            .collect();
        assert!(
            noko_plugin_instagram_read::operations::plan_operation(
                &command,
                &options,
                Some("default_account")
            )
            .is_err()
        );
    }
}
#[test]
fn validates_reader_envelope() {
    let output = br#"{"ok":true,"data":[{"id":"synthetic"}],"paging":{"after":"next"}}"#;
    assert_eq!(
        InstagramWorkflowCommand
            .output(&target("read"), output)
            .unwrap(),
        json!({"data":[{"id":"synthetic"}],"paging":{"after":"next"}})
    );
    assert!(
        InstagramWorkflowCommand
            .output(&target("write"), output)
            .is_err()
    );
    assert!(
        InstagramWorkflowCommand
            .output(
                &target("read"),
                br#"{"ok":false,"data":null,"paging":null}"#
            )
            .is_err()
    );
}
