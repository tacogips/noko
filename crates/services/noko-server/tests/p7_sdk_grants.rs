use noko_ai_agents::{
    core::SecretString,
    driver::httpturn::{
        BufferedHttpResponse, HttpRequest, StreamingHttpResponse, StreamingHttpTransport,
        TransportFailure,
    },
    executor::BoxFuture,
};
use noko_server::builtin_execution::typesafe_binding::TypeSafeGrant;
use serde_json::json;
use std::{collections::BTreeSet, sync::Mutex, time::Duration};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Fake(Mutex<Vec<HttpRequest>>);
impl StreamingHttpTransport for Fake {
    fn send_buffered<'a>(
        &'a self,
        request: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            self.0.lock().unwrap().push(request);
            Ok(BufferedHttpResponse {
                status: 200,
                headers: Default::default(),
                body: br#"{"model":"fixture","answers":{"question":{"type":"noul","noul":0.8}},"usage":null}"#.to_vec(),
            })
        })
    }
    fn send_streaming<'a>(
        &'a self,
        _: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async { panic!("unexpected streaming request") })
    }
}

#[tokio::test]
async fn typesafe_grant_bounds_enforced() {
    let grant = TypeSafeGrant {
        credential: SecretString::new("synthetic"),
        base_url: "https://api.typesafe.ai/v1".into(),
        question_kinds: BTreeSet::from(["Noul".into()]),
        max_items: 1,
        timeout: Duration::from_secs(1),
    };
    let transport = Fake::default();
    let cancel = CancellationToken::new();
    let input = json!({"model":"fixture", "state":"fixture", "questions": {"a":{"type":"noul","instructions":"a"}, "b":{"type":"noul","instructions":"b"}}});
    assert!(grant.evaluate(input, &transport, &cancel).await.is_err());
    let input = json!({"model":"fixture", "state":"fixture", "questions": {"a":{"type":"score","instructions":"a","criteria":["x","y"]}}});
    assert!(grant.evaluate(input, &transport, &cancel).await.is_err());
    for field in ["base_url", "env", "api_key_env"] {
        let mut input = json!({"model":"fixture", "state":"fixture", "questions": {"a":{"type":"noul","instructions":"a"}}});
        input[field] = json!("untrusted");
        assert!(grant.evaluate(input, &transport, &cancel).await.is_err());
    }
    let input = json!({"model":"fixture", "state":"fixture", "questions": {}});
    assert!(grant.evaluate(input, &transport, &cancel).await.is_err());
    assert!(transport.0.lock().unwrap().is_empty());
}

#[cfg(unix)]
#[test]
fn cursor_launcher_never_from_workflow() {
    use noko_server::builtin_execution::sdk_worker::{SdkWorkerGrant, SdkWorkerKind, config};
    use noko_workflow::model::WorkflowId;
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().canonicalize().unwrap();
    let launcher = cwd.join("launcher");
    std::fs::write(&launcher, "fixture").unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow = WorkflowId::new("fixture").unwrap();
    let mut grant = SdkWorkerGrant::cursor_acp(
        workflow.clone(),
        launcher,
        cwd,
        Duration::from_secs(5),
        1024,
        1024,
    );
    grant.models.insert("cursor".into());
    grant.default_model = "cursor".into();
    let authorized = grant
        .authorize(&workflow, SdkWorkerKind::Cursor, false)
        .unwrap();
    for field in ["launcher", "cursorLauncher", "cwd"] {
        let mut input = json!({"promptTemplate": "fixture"});
        input[field] = json!("/attacker/path");
        assert!(
            config::parse(
                Some("1"),
                input.as_object().unwrap(),
                &json!({}),
                &authorized
            )
            .is_err()
        );
    }
}

#[tokio::test]
async fn typesafe_uses_mock_endpoint() {
    let transport = Fake::default();
    let grant = TypeSafeGrant {
        credential: SecretString::new("synthetic"),
        base_url: "http://127.0.0.1:45678/v1".into(),
        question_kinds: BTreeSet::from(["Noul".into()]),
        max_items: 1,
        timeout: Duration::from_secs(1),
    };
    let result = grant.evaluate(
        json!({"model":"fixture","state":"fixture","questions":{"question":{"type":"noul","instructions":"fixture"}}}),
        &transport,
        &CancellationToken::new(),
    ).await.unwrap();
    assert_eq!(result["answers"]["question"]["noul"], 0.8);
    let requests = transport.0.lock().unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].url, "http://127.0.0.1:45678/v1/systemone");
    assert_eq!(requests[0].headers["authorization"], "Bearer synthetic");
}

#[tokio::test]
#[ignore = "requires explicit live smoke opt-in"]
async fn typesafe_live_smoke() {
    if std::env::var("NOKO_LIVE_SMOKE").as_deref() != Ok("1") {
        return;
    }
    let credential =
        std::env::var("TYPESAFE_API_KEY").expect("TYPESAFE_API_KEY required for live smoke");
    let grant = TypeSafeGrant {
        credential: SecretString::new(&credential),
        base_url: "https://api.typesafe.ai/v1".into(),
        question_kinds: BTreeSet::from(["Noul".into()]),
        max_items: 1,
        timeout: Duration::from_secs(30),
    };
    let model = std::env::var("NOKO_TYPESAFE_SMOKE_MODEL")
        .expect("NOKO_TYPESAFE_SMOKE_MODEL required for live smoke");
    grant.evaluate(
        json!({"model":model, "state":"fixture", "questions":{"question":{"type":"noul","instructions":"Is this a smoke test?"}}}),
        &noko_ai_agents::driver::httpturn::HttpxTransport::new(),
        &CancellationToken::new(),
    ).await.expect("live TypeSafe request failed");
}

#[tokio::test]
async fn typesafe_missing_grant_unavailable() {
    use noko_adapter::workflow_plugin::BuiltinWorkflow;
    use noko_server::builtin_execution::typesafe_binding::TypeSafeHost;
    use noko_session::{
        AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    };
    use noko_workflow::model::WorkflowId;
    use std::sync::Arc;

    struct Fallback;
    impl BuiltinWorkflow for Fallback {
        fn execute<'a>(
            &'a self,
            _: &'a str,
            _: &'a PluginExecutionRequest,
        ) -> AdapterFuture<'a, NodeOutcome> {
            Box::pin(async { Err(AdapterError("unavailable".into())) })
        }
    }
    let workflow = WorkflowId::new("fixture").unwrap();
    let transport = Arc::new(Fake::default());
    let host = TypeSafeHost {
        workflow_id: workflow.clone(),
        grant: None,
        transport: transport.clone(),
        fallback: Arc::new(Fallback),
    };
    let request = PluginExecutionRequest {
        operation_id: "fixture".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let config = json!({"model":"fixture","state":"fixture","questions":{"question":{"type":"noul","instructions":"fixture"}}});
    assert!(
        host.execute_for_workflow(
            "noko/typesafe-decision",
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: config.as_object()
            },
            &workflow
        )
        .await
        .is_err()
    );
    assert!(transport.0.lock().unwrap().is_empty());
}

#[cfg(unix)]
#[test]
fn kiro_grant_requires_launcher_and_rejects_unlisted_models() {
    use noko_server::builtin_execution::sdk_worker::{SdkWorkerGrant, SdkWorkerKind, config};
    use noko_workflow::model::WorkflowId;
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().canonicalize().unwrap();
    let launcher = cwd.join("launcher");
    std::fs::write(&launcher, "fixture").unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow = WorkflowId::new("fixture").unwrap();
    let mut grant = SdkWorkerGrant::kiro_acp(
        workflow.clone(),
        launcher,
        cwd,
        Duration::from_secs(5),
        1024,
        1024,
    );
    grant.models.insert("kiro".into());
    grant.default_model = "kiro".into();
    let authorized = grant
        .authorize(&workflow, SdkWorkerKind::Kiro, false)
        .unwrap();
    assert!(
        config::parse(
            Some("1"),
            json!({"promptTemplate":"hello", "model":"wrong"})
                .as_object()
                .unwrap(),
            &json!({}),
            &authorized
        )
        .is_err()
    );
    grant.acp_launcher = None;
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::Kiro, false)
            .is_none()
    );
}

#[cfg(unix)]
#[test]
fn kiro_grant_rejects_unsafe_launcher() {
    use noko_server::builtin_execution::sdk_worker::{SdkWorkerGrant, SdkWorkerKind};
    use noko_workflow::model::WorkflowId;
    use std::os::unix::fs::{PermissionsExt, symlink};

    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().canonicalize().unwrap();
    let launcher = cwd.join("launcher");
    std::fs::write(&launcher, "fixture").unwrap();
    let workflow = WorkflowId::new("fixture").unwrap();
    let check = |path| {
        let mut grant = SdkWorkerGrant::kiro_acp(
            workflow.clone(),
            path,
            cwd.clone(),
            Duration::from_secs(5),
            1024,
            1024,
        );
        grant.models.insert("kiro".into());
        grant.default_model = "kiro".into();
        grant
            .authorize(&workflow, SdkWorkerKind::Kiro, false)
            .is_some()
    };
    for mode in [0o777, 0o722] {
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(mode)).unwrap();
        assert!(!check(launcher.clone()));
    }
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    assert!(check(launcher.clone()));
    let link = cwd.join("link");
    symlink(&launcher, &link).unwrap();
    assert!(!check(link));
}

#[cfg(unix)]
#[test]
fn opencode_grant_requires_safe_launcher_and_catalog_model() {
    use noko_server::builtin_execution::sdk_worker::{SdkWorkerGrant, SdkWorkerKind, config};
    use noko_workflow::model::WorkflowId;
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().canonicalize().unwrap();
    let launcher = cwd.join("launcher");
    std::fs::write(&launcher, "fixture").unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow = WorkflowId::new("fixture").unwrap();
    let mut grant = SdkWorkerGrant::opencode_acp(
        workflow.clone(),
        launcher,
        cwd,
        Duration::from_secs(5),
        1024,
        1024,
    );
    grant.models.insert("opencode".into());
    grant.default_model = "opencode".into();
    let authorized = grant
        .authorize(&workflow, SdkWorkerKind::OpenCode, false)
        .unwrap();
    assert!(
        config::parse(
            Some("1"),
            json!({"promptTemplate":"hello", "model":"wrong"})
                .as_object()
                .unwrap(),
            &json!({}),
            &authorized
        )
        .is_err()
    );
    grant.acp_launcher = None;
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::OpenCode, false)
            .is_none()
    );
}

#[cfg(unix)]
#[tokio::test]
async fn opencode_permission_respects_grant_and_selects_only_allow_once() {
    use noko_server::builtin_execution::sdk_worker::{
        SdkWorkerGrant, SdkWorkerKind, config::WorkerConfig, transport,
    };
    use noko_workflow::model::WorkflowId;
    use std::{os::unix::fs::PermissionsExt, sync::Arc};

    for (allowed, expected) in [
        (None, "cancelled"),
        (Some("read"), "cancelled"),
        (Some("execute"), "selected"),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let cwd = dir.path().canonicalize().unwrap();
        let launcher = cwd.join("agent");
        let script = format!(
            r#"#!/usr/bin/python3
import sys,json
for line in sys.stdin:
 m=json.loads(line); method=m.get('method')
 if method=='initialize': result={{'protocolVersion':1}}
 elif method=='session/new': result={{'sessionId':'s'}}
 elif method=='session/prompt':
  print(json.dumps({{'jsonrpc':'2.0','id':77,'method':'session/request_permission','params':{{'sessionId':'s','toolCall':{{'toolCallId':'t','title':'run','kind':'execute'}},'options':[{{'optionId':'always','name':'always','kind':'allow_always'}},{{'optionId':'once','name':'once','kind':'allow_once'}}]}}}}),flush=True)
  answer=json.loads(sys.stdin.readline())['result']['outcome']
  assert answer['outcome']=='{expected}'
  if answer['outcome']=='selected': assert answer['optionId']=='once'
  print(json.dumps({{'jsonrpc':'2.0','method':'session/update','params':{{'sessionId':'s','update':{{'sessionUpdate':'agent_message_chunk','content':{{'type':'text','text':'ok'}}}}}}}}),flush=True)
  result={{'stopReason':'end_turn'}}
 else: continue
 print(json.dumps({{'jsonrpc':'2.0','id':m['id'],'result':result}}),flush=True)
"#
        );
        std::fs::write(&launcher, script).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let workflow = WorkflowId::new("fixture").unwrap();
        let mut grant = SdkWorkerGrant::opencode_acp(
            workflow.clone(),
            launcher,
            cwd,
            Duration::from_secs(10),
            1024,
            1024,
        );
        grant.models.insert("opencode".into());
        grant.default_model = "opencode".into();
        if let Some(kind) = allowed {
            grant.allowed_tool_kinds.insert(kind.into());
        }
        let authorized = grant
            .authorize(&workflow, SdkWorkerKind::OpenCode, false)
            .unwrap();
        let result = transport::execute(
            &authorized,
            WorkerConfig {
                model: "opencode".into(),
                prompt: "hello".into(),
                system_prompt: None,
                max_tokens: None,
            },
            Arc::new(Fake::default()),
            Arc::new(noko_clock::SystemClock),
            CancellationToken::new(),
            Duration::from_secs(10),
        )
        .await;
        assert!(result.is_ok(), "permission case {allowed:?}: {result:?}");
    }
}

#[cfg(unix)]
#[test]
fn pi_worker_requires_verified_host_launcher() {
    use noko_server::builtin_execution::sdk_worker::{SdkWorkerGrant, SdkWorkerKind};
    use noko_workflow::model::WorkflowId;
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().canonicalize().unwrap();
    let launcher = cwd.join("pi-launcher");
    std::fs::write(&launcher, "fixture").unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow = WorkflowId::new("fixture").unwrap();
    let mut grant = SdkWorkerGrant::pi_rpc(
        workflow.clone(),
        launcher,
        cwd,
        Duration::from_secs(5),
        1024,
        1024,
    );
    grant.default_model = "pi".into();
    grant.models.insert("pi".into());
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::Pi, false)
            .is_some()
    );
    grant.acp_launcher = None;
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::Pi, false)
            .is_none()
    );
}

#[cfg(unix)]
#[test]
fn muse_grant_enforces_launcher_credentials_and_model() {
    use noko_server::builtin_execution::sdk_worker::{SdkWorkerGrant, SdkWorkerKind, config};
    use noko_workflow::model::WorkflowId;
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().canonicalize().unwrap();
    let launcher = cwd.join("launcher");
    std::fs::write(&launcher, "fixture").unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow = WorkflowId::new("fixture").unwrap();
    let mut grant = SdkWorkerGrant::muse_acp(
        workflow.clone(),
        launcher.clone(),
        cwd,
        Duration::from_secs(5),
        1024,
        1024,
    );
    grant.models.insert("model-a".into());
    grant.default_model = "model-a".into();
    assert_eq!(
        SdkWorkerKind::from_id("noko/muse-sdk-worker"),
        Some(SdkWorkerKind::Muse)
    );
    assert_eq!(SdkWorkerKind::Muse.provider(), "muse");
    assert_eq!(SdkWorkerKind::Muse.backend(), "museAcpAgent");
    let authorized = grant
        .authorize(&workflow, SdkWorkerKind::Muse, false)
        .unwrap();
    let parse = |value: serde_json::Value| {
        config::parse(
            Some("1"),
            value.as_object().unwrap(),
            &json!({}),
            &authorized,
        )
    };
    assert_eq!(
        parse(json!({"promptTemplate":"hello"})).unwrap().model,
        "model-a"
    );
    assert!(parse(json!({"promptTemplate":"hello", "model":"wrong"})).is_err());
    assert!(parse(json!({"promptTemplate":"hello", "maxTokens":1})).is_err());
    assert!(parse(json!({"promptTemplate":"hello", "systemPromptTemplate":"x"})).is_err());
    grant.credential = SecretString::new("synthetic");
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::Muse, false)
            .is_none()
    );
    grant.credential = SecretString::new("");
    grant.base_url = Some("https://example.com".parse().unwrap());
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::Muse, false)
            .is_none()
    );
    grant.base_url = None;
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o777)).unwrap();
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::Muse, false)
            .is_none()
    );
    grant.acp_launcher = None;
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::Muse, false)
            .is_none()
    );
}
