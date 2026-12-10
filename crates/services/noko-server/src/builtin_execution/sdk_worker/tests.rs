use super::{SdkWorkerGrant, SdkWorkerKind, config, output::TextAccumulator};
use noko_ai_agents::core::SecretString;
use noko_redact::Redactor;
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
use std::time::Duration;

fn grant() -> SdkWorkerGrant {
    SdkWorkerGrant {
        workflow_id: WorkflowId::new("flow").unwrap(),
        kind: SdkWorkerKind::Codex,
        acp_launcher: None,
        credential: SecretString::new("synthetic-secret"),
        base_url: None,
        models: ["allowed".into()].into(),
        allowed_tool_kinds: Default::default(),
        default_model: "allowed".into(),
        timeout: Duration::from_secs(2),
        max_prompt_bytes: 100,
        max_output_bytes: 1024,
        max_tokens_ceiling: 10,
    }
}
fn parse(value: Value) -> Result<config::WorkerConfig, noko_session::AdapterError> {
    let g = grant();
    let auth = g.authorize(&g.workflow_id, g.kind, false).unwrap();
    config::parse(
        Some("1"),
        value.as_object().unwrap(),
        &json!({"message":"hello"}),
        &auth,
    )
}

#[tokio::test]
async fn sdk_worker_preserves_fallback_step_context() {
    use noko_adapter::workflow_plugin::BuiltinWorkflow;
    use noko_session::{
        AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginDispatchContext,
        PluginExecutionRequest,
    };
    use noko_workflow::model::StepId;
    use std::sync::Arc;

    struct Fallback;
    impl BuiltinWorkflow for Fallback {
        fn execute<'a>(
            &'a self,
            _: &'a str,
            _: &'a PluginExecutionRequest,
        ) -> AdapterFuture<'a, NodeOutcome> {
            Box::pin(async { Err(AdapterError("missing step context".into())) })
        }
        fn execute_for_step<'a>(
            &'a self,
            _: &'a str,
            _: &'a PluginExecutionRequest,
            _: PluginAuthoredContext<'a>,
            context: PluginDispatchContext<'a>,
        ) -> AdapterFuture<'a, NodeOutcome> {
            Box::pin(async move {
                Ok(NodeOutcome {
                    output: json!(context.step_id.as_str()),
                })
            })
        }
    }

    let workflow_id = WorkflowId::new("flow").unwrap();
    let host = super::SdkWorkerHost {
        workflow_id: workflow_id.clone(),
        grants: Default::default(),
        transport: Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport),
        clock: Arc::new(noko_clock::SystemClock),
        timeout: Duration::from_secs(1),
        allow_loopback_http: false,
        fallback: Arc::new(Fallback),
    };
    let result = host
        .execute_for_step(
            "noko/array-select",
            &PluginExecutionRequest {
                operation_id: "fixture".into(),
                input: Value::Null,
                attachments: Vec::new(),
                cancel: tokio_util::sync::CancellationToken::new(),
            },
            PluginAuthoredContext::default(),
            PluginDispatchContext {
                workflow_id: &workflow_id,
                step_id: &StepId::new("fixture-step").unwrap(),
                execution_identity: None,
                fanout_join: None,
            },
        )
        .await
        .unwrap();
    assert_eq!(result.output, json!("fixture-step"));
}
#[test]
fn sdk_worker_strict_parser_rejects_authority_and_invalid_values() {
    for key in [
        "baseURL",
        "apiKeyEnv",
        "env",
        "tools",
        "mcpServers",
        "cwd",
        "postprocess",
        "inlineDataParts",
        "unknown",
    ] {
        let mut value = json!({"promptTemplate":"hello", "model":"allowed"});
        value
            .as_object_mut()
            .unwrap()
            .insert(key.into(), json!("forged"));
        assert!(parse(value).is_err(), "{key}");
    }
    for value in [
        json!({}),
        json!({"promptTemplate":"hello", "model":"other"}),
        json!({"promptTemplate":"hello", "model":"allowed", "maxTokens":0}),
        json!({"promptTemplate":"hello", "model":"allowed", "maxTokens":11}),
        json!({"promptTemplate":"hello", "model":"allowed", "variables":[]}),
    ] {
        assert!(parse(value).is_err());
    }
    let g = grant();
    let auth = g.authorize(&g.workflow_id, g.kind, false).unwrap();
    assert!(
        config::parse(
            Some("2"),
            json!({"promptTemplate":"hi"}).as_object().unwrap(),
            &json!({}),
            &auth
        )
        .is_err()
    );
}
#[test]
fn sdk_worker_renders_variables_and_enforces_prompt_limit() {
    let parsed = parse(json!({"promptTemplate":"{{greeting}}", "model":"allowed", "variables":{"greeting":"{{input.message}}"}, "maxTokens":10})).unwrap();
    assert_eq!(parsed.prompt, "hello");
    assert_eq!(parsed.model, "allowed");
    assert!(parse(json!({"promptTemplate":"x".repeat(101), "model":"allowed"})).is_err());
    assert!(parse(json!({"promptTemplate":"{{missing}}", "model":"allowed"})).is_err());
}
#[test]
fn sdk_worker_grant_is_workflow_vendor_and_endpoint_scoped() {
    let mut g = grant();
    assert!(g.authorizes(
        &WorkflowId::new("flow").unwrap(),
        SdkWorkerKind::Codex,
        false
    ));
    assert!(!g.authorizes(
        &WorkflowId::new("other").unwrap(),
        SdkWorkerKind::Codex,
        false
    ));
    assert!(!g.authorizes(&g.workflow_id, SdkWorkerKind::Claude, false));
    g.base_url = Some("http://127.0.0.1:1234".parse().unwrap());
    assert!(!g.authorizes(&g.workflow_id, SdkWorkerKind::Codex, false));
    assert!(g.authorizes(&g.workflow_id, SdkWorkerKind::Codex, true));
    g.base_url = Some("http://example.com".parse().unwrap());
    assert!(!g.authorizes(&g.workflow_id, SdkWorkerKind::Codex, true));
}
#[test]
fn sdk_worker_output_rejects_overflow_and_forgery_and_redacts() {
    let g = grant();
    let auth = g.authorize(&g.workflow_id, g.kind, false).unwrap();
    let mut text = TextAccumulator::new(4);
    assert!(text.push("12345").is_err());
    assert!(
        text.finish(SdkWorkerKind::Codex, "allowed", &auth, &Redactor::new())
            .is_err()
    );
    let mut text = TextAccumulator::new(1024);
    text.push("  synthetic-secret hello  ").unwrap();
    assert!(
        text.finish(SdkWorkerKind::Claude, "allowed", &auth, &Redactor::new())
            .is_err()
    );
    let mut text = TextAccumulator::new(1024);
    text.push("synthetic-secret hello").unwrap();
    let out = text
        .finish(SdkWorkerKind::Codex, "allowed", &auth, &Redactor::new())
        .unwrap();
    assert_eq!(out["text"], "[REDACTED] hello");
    assert_eq!(out["addon"], "noko/codex-sdk-worker");
    let mut text = TextAccumulator::new(1024);
    text.push(" ").unwrap();
    assert!(
        text.finish(SdkWorkerKind::Codex, "allowed", &auth, &Redactor::new())
            .is_err()
    );
}

#[path = "transport_tests.rs"]
mod transport_tests;

#[cfg(unix)]
#[test]
fn cursor_grant_admits_only_acp_configuration_without_http_fields() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().canonicalize().unwrap();
    let launcher = cwd.join("launcher");
    std::fs::write(&launcher, "fixture").unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow = WorkflowId::new("flow").unwrap();
    let mut grant = SdkWorkerGrant::cursor_acp(
        workflow.clone(),
        launcher,
        cwd,
        Duration::from_secs(1),
        100,
        1024,
    );
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::Cursor, false)
            .is_none()
    );
    grant.models.insert("allowed".into());
    grant.default_model = "allowed".into();
    let auth = grant
        .authorize(&workflow, SdkWorkerKind::Cursor, false)
        .unwrap();
    let valid = json!({"promptTemplate":"hello"});
    let parsed = config::parse(Some("1"), valid.as_object().unwrap(), &Value::Null, &auth).unwrap();
    assert_eq!(parsed.model, "allowed");
    let explicit = json!({"promptTemplate":"hello", "model":"allowed"});
    assert!(
        config::parse(
            Some("1"),
            explicit.as_object().unwrap(),
            &Value::Null,
            &auth
        )
        .is_ok()
    );
    let wrong = json!({"promptTemplate":"hello", "model":"other"});
    assert!(config::parse(Some("1"), wrong.as_object().unwrap(), &Value::Null, &auth).is_err());
    for field in ["maxTokens", "systemPromptTemplate"] {
        let mut invalid = valid.as_object().unwrap().clone();
        invalid.insert(field.into(), json!("untrusted"));
        assert!(config::parse(Some("1"), &invalid, &Value::Null, &auth).is_err());
    }
    assert!(
        grant
            .authorize(
                &WorkflowId::new("other").unwrap(),
                SdkWorkerKind::Cursor,
                false
            )
            .is_none()
    );
}
