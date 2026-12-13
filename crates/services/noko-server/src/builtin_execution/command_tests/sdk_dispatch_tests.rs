use super::*;
use crate::builtin_execution::sdk_worker::{SdkWorkerGrant, SdkWorkerKind};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[tokio::test]
async fn sdk_worker_catalog_dispatch_three_vendors() {
    for (kind, response, scenario) in [
        (
            SdkWorkerKind::Codex,
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hi\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
            "ok",
        ),
        (
            SdkWorkerKind::Claude,
            "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n",
            "ok",
        ),
        (
            SdkWorkerKind::Gemini,
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hi\"}]},\"finishReason\":\"STOP\"}]}\n\n",
            "ok",
        ),
        (SdkWorkerKind::Codex, "", "missing"),
        (SdkWorkerKind::Codex, "", "origin"),
        (SdkWorkerKind::Cursor, "", "cursor"),
        (SdkWorkerKind::Codex, "", "forged"),
        (SdkWorkerKind::Codex, "", "model"),
        (SdkWorkerKind::Codex, "", "timeout"),
        (SdkWorkerKind::Codex, "", "cancel"),
        (
            SdkWorkerKind::Codex,
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"invented-secret\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
            "redact",
        ),
        (
            SdkWorkerKind::Codex,
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hi\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
            "overflow",
        ),
    ] {
        let (temp, mut host, _, _) = fixture();
        let root = temp.path().canonicalize().unwrap();
        let workflow_dir = root.join("workflows/flow");
        std::fs::create_dir_all(&workflow_dir).unwrap();
        std::fs::write(workflow_dir.join("workflow.json"), serde_json::to_vec(&json!({"id":"flow","nodes":[{"id":"sdk","kind":"plugin","pluginId":kind.id(),"version":"1","config":{"model":"test-model","promptTemplate":"hello"}}],"steps":[{"id":"s","nodeId":"sdk"}]})).unwrap()).unwrap();
        let catalog = Arc::new(Catalog::new(
            root.join("project"),
            root.clone(),
            MutableRegistry::new(root.join("temporary-workflows"), root.clone()),
        ));
        let origin = catalog
            .resolve(&WorkflowQuery {
                scope: WorkflowScope::Auto,
                name: "flow".into(),
                origin_id: None,
                include_deactivated: false,
            })
            .unwrap()
            .candidate
            .origin_id;
        let mut grant = host
            .ports
            .grants
            .remove(&("origin".into(), WorkflowId::new("flow").unwrap()))
            .unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let (started_tx, mut started_rx) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut data = Vec::new();
            let mut buf = [0; 4096];
            loop {
                let n = stream.read(&mut buf).await.unwrap();
                assert!(n > 0);
                data.extend_from_slice(&buf[..n]);
                if let Some(end) = data.windows(4).position(|w| w == b"\r\n\r\n") {
                    let headers = String::from_utf8_lossy(&data[..end]);
                    let len: usize = headers
                        .lines()
                        .find_map(|line| {
                            line.to_ascii_lowercase()
                                .strip_prefix("content-length:")
                                .and_then(|v| v.trim().parse().ok())
                        })
                        .unwrap();
                    if data.len() >= end + 4 + len {
                        break;
                    }
                }
            }
            assert!(String::from_utf8_lossy(&data).contains("test-model"));
            let _ = started_tx.send(());
            if scenario == "timeout" || scenario == "cancel" {
                let _ = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut buf)).await;
                return;
            }
            let message = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                response.len(),
                response
            );
            stream.write_all(message.as_bytes()).await.unwrap();
        });
        grant.sdk_workers.insert(
            kind,
            SdkWorkerGrant {
                workflow_id: WorkflowId::new(if scenario == "forged" {
                    "other"
                } else {
                    "flow"
                })
                .unwrap(),
                kind,
                acp_launcher: None,
                allowed_tool_kinds: Default::default(),
                credential: "invented-secret".into(),
                base_url: Some(format!("http://{address}/v1").parse().unwrap()),
                models: [if scenario == "model" {
                    "other-model"
                } else {
                    "test-model"
                }
                .into()]
                .into(),
                default_model: if scenario == "model" {
                    "other-model"
                } else {
                    "test-model"
                }
                .into(),
                timeout: if scenario == "timeout" {
                    Duration::from_millis(100)
                } else {
                    Duration::from_secs(2)
                },
                max_prompt_bytes: 4096,
                max_output_bytes: if scenario == "overflow" { 1 } else { 4096 },
                max_tokens_ceiling: 100,
            },
        );
        if scenario == "missing" {
            grant.sdk_workers.clear();
        }
        host.ports.sdk_allow_loopback_http = true;
        // The driver admits loopback only when the transport itself does.
        host.ports.sdk_transport =
            Arc::new(noko_ai_agents::driver::httpturn::LoopbackHttpxTransport);
        host.ports.grants.insert(
            (
                if scenario == "origin" {
                    "forged-origin".into()
                } else {
                    origin.clone()
                },
                WorkflowId::new("flow").unwrap(),
            ),
            grant,
        );
        let factory = Arc::new(InlineCatalogFactory {
            catalog,
            selectors: [("flow".into(), (origin, WorkflowId::new("flow").unwrap()))].into(),
            plugins: noko_workflow::validate::PluginCatalog {
                allowed: [PluginId::new(kind.id()).unwrap()].into(),
            },
            actions: vec![],
            max_loop_iterations: 0,
            ports: InlineDispatchPorts {
                clock: host.ports.clock.clone(),
                monitored: Arc::new(Ports),
                monitored_factory: None,
                output: Arc::new(Ports),
                projector: Arc::new(Ports),
                plugin_resolver: None,
                plugin_executor: None,
                distributed: None,
                inputs: Default::default(),
            },
        });
        let composed = catalog_execution_factory(factory, Arc::new(Ports), host.ports);
        if scenario == "origin" {
            assert!(composed.is_err());
            assert!(
                tokio::time::timeout(Duration::from_millis(100), &mut started_rx)
                    .await
                    .is_err()
            );
            server.abort();
            let _ = server.await;
            continue;
        }
        let composed = composed.unwrap();
        let trusted = composed.resolve("flow", None).unwrap();
        let workflow = DefaultValidator
            .validate(
                trusted.definition,
                &ValidationContext {
                    catalog: &trusted.catalog,
                    actions: &trusted.actions,
                },
            )
            .unwrap();
        let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
        let now = chrono::Utc::now();
        let sid = SessionId::new("session").unwrap();
        let snapshot = SessionSnapshot {
            session_id: sid.clone(),
            root_session_id: sid,
            parent_session_id: None,
            workflow_id: WorkflowId::new("flow").unwrap(),
            status: SessionStatus::Running,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        let cancel = CancellationToken::new();
        let execution_id = ExecutionId::new("attempt").unwrap();
        let execution = driver.execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &execution_id,
            cancel.clone(),
        );
        tokio::pin!(execution);
        if scenario == "cancel" {
            tokio::select! {
                started = tokio::time::timeout(Duration::from_secs(2), &mut started_rx) => { started.unwrap().unwrap(); }
                _ = &mut execution => panic!("execution ended before cancellation"),
            }
            cancel.cancel();
        }
        let outcome = tokio::time::timeout(Duration::from_secs(3), execution)
            .await
            .unwrap();
        match scenario {
            "ok" => {
                let outcome = outcome.unwrap();
                assert_eq!(outcome.accepted_output["text"], "hi");
                assert_eq!(outcome.accepted_output["provider"], kind.provider());
            }
            "redact" => {
                let text = outcome.unwrap().accepted_output.to_string();
                assert!(!text.contains("invented-secret"));
            }
            _ => assert!(
                outcome.is_err(),
                "scenario {scenario} unexpectedly succeeded"
            ),
        }
        if ["missing", "forged", "model", "origin", "cursor"].contains(&scenario) {
            assert!(
                tokio::time::timeout(Duration::from_millis(100), &mut started_rx)
                    .await
                    .is_err()
            );
            server.abort();
            let _ = server.await;
        } else {
            server.await.unwrap();
        }
    }
}

#[cfg(unix)]
#[tokio::test]
async fn cursor_acp_grant_routes_through_catalog_factory() {
    use std::os::unix::fs::PermissionsExt;
    let (temp, mut host, _, _) = fixture();
    // The host ceiling also bounds the grant; process startup can exceed the
    // shared fixture's two-second ceiling under parallel test load.
    host.ports.timeout = Duration::from_secs(15);
    let root = temp.path().canonicalize().unwrap();
    let launcher = root.join("fixture-launcher");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, os, sys
assert sys.argv[1:] == ['acp']
assert 'PATH' not in os.environ
for line in sys.stdin:
    m = json.loads(line)
    method = m.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new':
        assert os.path.realpath(m['params']['cwd']) == os.getcwd()
        result = {'sessionId': 'test'}
    elif method == 'session/set_model':
        assert m['params']['modelId'] == 'cursor'
        result = {}
    elif method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'factory-reply'}}}}), flush=True)
        result = {'stopReason':'end_turn'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), serde_json::to_vec(&json!({"id":"flow","nodes":[{"id":"sdk","kind":"plugin","pluginId":"noko/cursor-sdk-worker","version":"1","config":{"promptTemplate":"hello"}}],"steps":[{"id":"s","nodeId":"sdk"}]})).unwrap()).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.clone()),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let workflow_id = WorkflowId::new("flow").unwrap();
    let mut grant = host
        .ports
        .grants
        .remove(&("origin".into(), workflow_id.clone()))
        .unwrap();
    let mut cursor = SdkWorkerGrant::cursor_acp(
        workflow_id.clone(),
        launcher,
        root.clone(),
        Duration::from_secs(15),
        4096,
        4096,
    );
    cursor.models.insert("cursor".into());
    cursor.default_model = "cursor".into();
    grant.sdk_workers.insert(SdkWorkerKind::Cursor, cursor);
    host.ports
        .grants
        .insert((origin.clone(), workflow_id.clone()), grant);
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, workflow_id.clone()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [PluginId::new(SdkWorkerKind::Cursor.id()).unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: host.ports.clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: Default::default(),
        },
    });
    let composed = catalog_execution_factory(factory, Arc::new(Ports), host.ports).unwrap();
    let trusted = composed.resolve("flow", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
    let now = chrono::Utc::now();
    let sid = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: sid.clone(),
        root_session_id: sid,
        parent_session_id: None,
        workflow_id,
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let outcome = tokio::time::timeout(
        Duration::from_secs(20),
        driver.execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &ExecutionId::new("attempt").unwrap(),
            CancellationToken::new(),
        ),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(outcome.accepted_output["text"], "factory-reply");
    assert_eq!(
        outcome.accepted_output["executionBackend"],
        "cursorAcpAgent"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn kiro_acp_grant_routes_through_catalog_factory() {
    use std::os::unix::fs::PermissionsExt;
    let (temp, mut host, _, _) = fixture();
    host.ports.timeout = Duration::from_secs(15);
    let root = temp.path().canonicalize().unwrap();
    let launcher = root.join("fixture-launcher");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, os, sys
assert sys.argv[1:] == ['acp']
assert 'PATH' not in os.environ
for line in sys.stdin:
    m = json.loads(line)
    method = m.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new':
        assert os.path.realpath(m['params']['cwd']) == os.getcwd()
        result = {'sessionId': 'test'}
    elif method == 'session/set_model':
        raise AssertionError('placeholder model must not trigger session/set_model')
    elif method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'factory-reply'}}}}), flush=True)
        result = {'stopReason':'end_turn'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), serde_json::to_vec(&json!({"id":"flow","nodes":[{"id":"sdk","kind":"plugin","pluginId":"noko/kiro-sdk-worker","version":"1","config":{"promptTemplate":"hello"}}],"steps":[{"id":"s","nodeId":"sdk"}]})).unwrap()).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.clone()),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let workflow_id = WorkflowId::new("flow").unwrap();
    let mut grant = host
        .ports
        .grants
        .remove(&("origin".into(), workflow_id.clone()))
        .unwrap();
    let mut kiro = SdkWorkerGrant::kiro_acp(
        workflow_id.clone(),
        launcher,
        root.clone(),
        Duration::from_secs(15),
        4096,
        4096,
    );
    kiro.models.insert("kiro".into());
    kiro.default_model = "kiro".into();
    grant.sdk_workers.insert(SdkWorkerKind::Kiro, kiro);
    host.ports
        .grants
        .insert((origin.clone(), workflow_id.clone()), grant);
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, workflow_id.clone()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [PluginId::new(SdkWorkerKind::Kiro.id()).unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: host.ports.clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: Default::default(),
        },
    });
    let composed = catalog_execution_factory(factory, Arc::new(Ports), host.ports).unwrap();
    let trusted = composed.resolve("flow", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
    let now = chrono::Utc::now();
    let sid = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: sid.clone(),
        root_session_id: sid,
        parent_session_id: None,
        workflow_id,
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let outcome = tokio::time::timeout(
        Duration::from_secs(20),
        driver.execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &ExecutionId::new("attempt").unwrap(),
            CancellationToken::new(),
        ),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(outcome.accepted_output["text"], "factory-reply");
    assert_eq!(outcome.accepted_output["executionBackend"], "kiroAcpAgent");
}

#[cfg(unix)]
#[tokio::test]
async fn muse_acp_grant_routes_through_catalog_factory() {
    use std::os::unix::fs::PermissionsExt;
    let (temp, mut host, _, _) = fixture();
    host.ports.timeout = Duration::from_secs(15);
    let root = temp.path().canonicalize().unwrap();
    let launcher = root.join("fixture-launcher");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, os, sys
assert sys.argv[1:] == ['acp', '--model', 'model-a']
assert 'PATH' not in os.environ
for line in sys.stdin:
    m = json.loads(line)
    method = m.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new':
        assert os.path.realpath(m['params']['cwd']) == os.getcwd()
        result = {'sessionId': 'test'}
    elif method == 'session/set_model':
        raise AssertionError('placeholder model must not trigger session/set_model')
    elif method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'factory-reply'}}}}), flush=True)
        result = {'stopReason':'end_turn'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), serde_json::to_vec(&json!({"id":"flow","nodes":[{"id":"sdk","kind":"plugin","pluginId":"noko/muse-sdk-worker","version":"1","config":{"promptTemplate":"hello"}}],"steps":[{"id":"s","nodeId":"sdk"}]})).unwrap()).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.clone()),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let workflow_id = WorkflowId::new("flow").unwrap();
    let mut grant = host
        .ports
        .grants
        .remove(&("origin".into(), workflow_id.clone()))
        .unwrap();
    let mut muse = SdkWorkerGrant::muse_acp(
        workflow_id.clone(),
        launcher,
        root.clone(),
        Duration::from_secs(15),
        4096,
        4096,
    );
    muse.models.insert("model-a".into());
    muse.default_model = "model-a".into();
    grant.sdk_workers.insert(SdkWorkerKind::Muse, muse);
    host.ports
        .grants
        .insert((origin.clone(), workflow_id.clone()), grant);
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, workflow_id.clone()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [PluginId::new(SdkWorkerKind::Muse.id()).unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: host.ports.clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: Default::default(),
        },
    });
    let composed = catalog_execution_factory(factory, Arc::new(Ports), host.ports).unwrap();
    let trusted = composed.resolve("flow", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
    let now = chrono::Utc::now();
    let sid = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: sid.clone(),
        root_session_id: sid,
        parent_session_id: None,
        workflow_id,
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let outcome = tokio::time::timeout(
        Duration::from_secs(20),
        driver.execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &ExecutionId::new("attempt").unwrap(),
            CancellationToken::new(),
        ),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(outcome.accepted_output["text"], "factory-reply");
    assert_eq!(outcome.accepted_output["executionBackend"], "museAcpAgent");
}

#[cfg(unix)]
#[tokio::test]
async fn opencode_acp_grant_routes_through_catalog_factory() {
    use std::os::unix::fs::PermissionsExt;
    let (temp, mut host, _, _) = fixture();
    host.ports.timeout = Duration::from_secs(15);
    let root = temp.path().canonicalize().unwrap();
    let launcher = root.join("fixture-launcher");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, os, sys
assert sys.argv[1:] == ['acp']
assert 'PATH' not in os.environ
for line in sys.stdin:
    m = json.loads(line)
    method = m.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new':
        assert os.path.realpath(m['params']['cwd']) == os.getcwd()
        result = {'sessionId': 'test'}
    elif method == 'session/set_model':
        raise AssertionError('placeholder model must not trigger session/set_model')
    elif method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'factory-reply'}}}}), flush=True)
        result = {'stopReason':'end_turn'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), serde_json::to_vec(&json!({"id":"flow","nodes":[{"id":"sdk","kind":"plugin","pluginId":"noko/opencode-sdk-worker","version":"1","config":{"promptTemplate":"hello"}}],"steps":[{"id":"s","nodeId":"sdk"}]})).unwrap()).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.clone()),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let workflow_id = WorkflowId::new("flow").unwrap();
    let mut grant = host
        .ports
        .grants
        .remove(&("origin".into(), workflow_id.clone()))
        .unwrap();
    let mut opencode = SdkWorkerGrant::opencode_acp(
        workflow_id.clone(),
        launcher,
        root.clone(),
        Duration::from_secs(15),
        4096,
        4096,
    );
    opencode.models.insert("opencode".into());
    opencode.default_model = "opencode".into();
    grant.sdk_workers.insert(SdkWorkerKind::OpenCode, opencode);
    host.ports
        .grants
        .insert((origin.clone(), workflow_id.clone()), grant);
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, workflow_id.clone()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: noko_plugin::catalog::BUILTIN_WORKFLOW_IDS
                .iter()
                .map(|id| PluginId::new(*id).unwrap())
                .collect(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: host.ports.clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: Default::default(),
        },
    });
    let composed = catalog_execution_factory(factory, Arc::new(Ports), host.ports).unwrap();
    let trusted = composed.resolve("flow", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
    let now = chrono::Utc::now();
    let sid = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: sid.clone(),
        root_session_id: sid,
        parent_session_id: None,
        workflow_id,
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let outcome = tokio::time::timeout(
        Duration::from_secs(20),
        driver.execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &ExecutionId::new("attempt").unwrap(),
            CancellationToken::new(),
        ),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(outcome.accepted_output["text"], "factory-reply");
    assert_eq!(
        outcome.accepted_output["executionBackend"],
        "opencodeAcpAgent"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn pi_rpc_grant_routes_through_catalog_factory() {
    use std::os::unix::fs::PermissionsExt;
    let (temp, mut host, _, _) = fixture();
    host.ports.timeout = Duration::from_secs(15);
    let root = temp.path().canonicalize().unwrap();
    let launcher = root.join("fixture-launcher");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    m = json.loads(line)
    cmd = m['type']
    if cmd == 'get_state': data = {}
    elif cmd == 'prompt': data = {'disposition': 'started'}
    else: continue
    print(json.dumps({'type':'response','id':m['id'],'command':cmd,'success':True,'data':data}), flush=True)
    if cmd == 'prompt':
        print(json.dumps({'type':'message_update','assistantMessageEvent':{'type':'text_delta','delta':'factory-reply'}}), flush=True)
        print(json.dumps({'type':'agent_settled'}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), serde_json::to_vec(&json!({"id":"flow","nodes":[{"id":"sdk","kind":"plugin","pluginId":"noko/pi-sdk-worker","version":"1","config":{"promptTemplate":"hello"}}],"steps":[{"id":"s","nodeId":"sdk"}]})).unwrap()).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.clone()),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let workflow_id = WorkflowId::new("flow").unwrap();
    let mut grant = host
        .ports
        .grants
        .remove(&("origin".into(), workflow_id.clone()))
        .unwrap();
    let mut pi = SdkWorkerGrant::pi_rpc(
        workflow_id.clone(),
        launcher,
        root.clone(),
        Duration::from_secs(15),
        4096,
        4096,
    );
    pi.models.insert("pi".into());
    pi.default_model = "pi".into();
    grant.sdk_workers.insert(SdkWorkerKind::Pi, pi);
    host.ports
        .grants
        .insert((origin.clone(), workflow_id.clone()), grant);
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, workflow_id.clone()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: noko_plugin::catalog::BUILTIN_WORKFLOW_IDS
                .iter()
                .map(|id| PluginId::new(*id).unwrap())
                .collect(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: host.ports.clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: Default::default(),
        },
    });
    let composed = catalog_execution_factory(factory, Arc::new(Ports), host.ports).unwrap();
    let trusted = composed.resolve("flow", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
    let now = chrono::Utc::now();
    let sid = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: sid.clone(),
        root_session_id: sid,
        parent_session_id: None,
        workflow_id,
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let outcome = tokio::time::timeout(
        Duration::from_secs(20),
        driver.execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &ExecutionId::new("attempt").unwrap(),
            CancellationToken::new(),
        ),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(outcome.accepted_output["text"], "factory-reply");
    assert_eq!(outcome.accepted_output["executionBackend"], "piRpcAgent");
}
