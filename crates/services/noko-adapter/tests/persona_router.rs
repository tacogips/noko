#![cfg(unix)]
use noko_adapter::workflow_plugin::{
    BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter,
    persona_router::{PersonaRouterBuiltin, RouterGrant, RouterPersonaGrant},
};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    PluginExecutor, PluginResolver,
};
use noko_workflow::{
    model::{PluginId, WorkflowId},
    plugin::AuthorizedPluginTarget,
};
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

struct Denied;
impl BuiltinWorkflow for Denied {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("disabled".into())) })
    }
}
impl WorkflowCommand for Denied {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        Err(AdapterError("disabled".into()))
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        Err(AdapterError("disabled".into()))
    }
}
fn grant() -> RouterGrant {
    RouterGrant {
        workflow_id: WorkflowId::new("flow").unwrap(),
        caller: "caller-a".into(),
        operation_id: "event-a".into(),
        event_scope: "room-a".into(),
        event_text: "Hello ＢＥＴＡ".into(),
        personas: vec![
            RouterPersonaGrant {
                id: "alpha".into(),
                scope: "room-a".into(),
            },
            RouterPersonaGrant {
                id: "beta".into(),
                scope: "room-a".into(),
            },
        ],
    }
}
async fn execute(
    grant: Option<RouterGrant>,
    scope: bool,
    workflow: &str,
    config: Value,
    input: Value,
) -> Result<NodeOutcome, AdapterError> {
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
    let registry = PluginInvocationRegistry::new();
    let host = PluginLaunchHost {
        app_root: ".".into(),
        owner_home: ".".into(),
        worker_executable: "unused".into(),
        api_url: None,
        build_runtime_parent: None,
        build_tools: BTreeMap::new(),
    };
    let builtins = PersonaRouterBuiltin {
        grant,
        fallback: Arc::new(Denied),
    };
    let adapter = WorkflowPluginAdapter {
        stores: &[],
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &[],
        commands: &Denied,
        builtins: &builtins,
        caller_ceiling: ScopeSet::new(if scope {
            vec!["noko/chat-persona-router"]
        } else {
            vec![]
        })
        .unwrap(),
        timeout: Duration::from_secs(1),
    };
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/chat-persona-router").unwrap(),
    };
    adapter.resolve(&target).unwrap();
    let request = PluginExecutionRequest {
        operation_id: "event-a".into(),
        input,
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    adapter
        .execute_for_workflow(
            &target,
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: config.as_object(),
            },
            &WorkflowId::new(workflow).unwrap(),
        )
        .await
}
fn config() -> Value {
    json!({"personas":[{"id":"alpha"},{"id":"beta", "aliases":["beta"]}],"defaultPersonaId":"alpha"})
}
#[tokio::test]
async fn authored_catalog_route_uses_trusted_event_and_denies_cross_scope() {
    let result = execute(
        Some(grant()),
        true,
        "flow",
        config(),
        json!({"request":"alpha", "caller":"forged", "scope":"room-b"}),
    )
    .await
    .unwrap();
    assert_eq!(result.output["payload"]["target"], "beta");
    assert_eq!(result.output["when"]["target_alpha"], false);
    assert_eq!(result.output["when"]["target_beta"], true);
    assert_eq!(result.output["when"]["always"], true);
    assert!(
        execute(None, true, "flow", config(), json!({}))
            .await
            .is_err()
    );
    assert!(
        execute(Some(grant()), false, "flow", config(), json!({}))
            .await
            .is_err()
    );
    assert!(
        execute(Some(grant()), true, "other", config(), json!({}))
            .await
            .is_err()
    );
    let mut wrong_operation = grant();
    wrong_operation.operation_id = "event-b".into();
    assert!(
        execute(Some(wrong_operation), true, "flow", config(), json!({}))
            .await
            .is_err()
    );
    let mut wrong = grant();
    wrong.personas[1].scope = "room-b".into();
    assert!(
        execute(Some(wrong), true, "flow", config(), json!({}))
            .await
            .is_err()
    );
    assert!(
        execute(
            Some(grant()),
            true,
            "flow",
            json!({"personas":[{"id":"other"}]}),
            json!({})
        )
        .await
        .is_err()
    );
    let mut huge = grant();
    huge.event_text = "a".repeat(16385);
    assert!(
        execute(Some(huge), true, "flow", config(), json!({}))
            .await
            .is_err()
    );
}

#[tokio::test]
async fn local_owner_routes_and_other_non_registry_callers_are_rejected() {
    let mut local = grant();
    local.caller = noko_workflow::LOCAL_OWNER.into();
    let result = execute(Some(local), true, "flow", config(), json!({}))
        .await
        .unwrap();
    assert_eq!(result.output["payload"]["target"], "beta");
    for caller in ["local:other", "other:owner", "local:owner:extra"] {
        let mut invalid = grant();
        invalid.caller = caller.into();
        assert!(
            execute(Some(invalid), true, "flow", config(), json!({}))
                .await
                .is_err()
        );
    }
}
