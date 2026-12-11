use super::*;
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
};
use tokio::io::{AsyncBufReadExt, BufReader};

type Captures = HashMap<PathBuf, Vec<(String, Value)>>;
fn captures() -> &'static Mutex<Captures> {
    static CAPTURES: OnceLock<Mutex<Captures>> = OnceLock::new();
    CAPTURES.get_or_init(|| Mutex::new(HashMap::new()))
}

pub(super) fn observe(root: &Path, op: &str, args: &Value) {
    if let Some(items) = captures().lock().unwrap().get_mut(root) {
        items.push((op.to_owned(), args.clone()));
    }
}

pub(in crate::composition::serve) fn begin(root: &Path) {
    captures()
        .lock()
        .unwrap()
        .insert(root.to_owned(), Vec::new());
}

pub(in crate::composition::serve) fn take(root: &Path) -> Vec<(String, Value)> {
    captures().lock().unwrap().remove(root).unwrap()
}

#[tokio::test]
async fn socket_plugin_requests_reach_dispatch_unchanged() {
    use noko_app_core::tui_bridge::PluginRequest;
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let root = home.join(".noko/app");
    std::fs::create_dir_all(&root).unwrap();
    let dir = home.join("sessions");
    noko_fsafe::ensure_private_dir(&dir, &Default::default()).unwrap();
    let monitor_store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&dir).unwrap(),
    ));
    let cancel = CancellationToken::new();
    let state = Arc::new(ServeState {
        monitor_store,
        monitor_notifier: None,
        execution: Arc::new(
            crate::composition::execution_factory::RequestExecutionFactory {
                registry: noko_plugin::invocation::PluginInvocationRegistry::new(),
                api_url: None,
            },
        ),
        cancel: cancel.clone(),
        profile_root: None,
        app_root: root.clone(),
        project_root: root.clone(),
    });
    let requests = [
        PluginRequest::Install {
            id: "unknown-catalog-entry".into(),
        },
        PluginRequest::Link {
            path: home.join("missing-link").display().to_string(),
        },
        PluginRequest::Enable {
            id: "missing-enable".into(),
        },
        PluginRequest::RunPinned {
            id: "missing-run@1.0.0".into(),
            action: "read".into(),
        },
    ];
    let expected: Vec<_> = requests
        .into_iter()
        .map(|r| ("tui.plugin".to_owned(), serde_json::to_value(r).unwrap()))
        .collect();
    begin(&root);
    let (client, server) = UnixStream::pair().unwrap();
    let task_cancel = cancel.clone();
    let task = tokio::spawn(async move {
        connection(server, &task_cancel, |line| {
            let state = state.clone();
            let cancel = task_cancel.clone();
            async move {
                let handoff =
                    HandoffService::new(state.app_root.clone(), noko_redact::Redactor::new());
                request(&line, "synthetic-token", &state, &cancel, &handoff).await
            }
        })
        .await;
    });
    let (read, mut write) = client.into_split();
    let mut read = BufReader::new(read);
    for (op, args) in &expected {
        let mut bytes =
            serde_json::to_vec(&json!({"token":"synthetic-token", "op":op, "args":args})).unwrap();
        bytes.push(b'\n');
        write.write_all(&bytes).await.unwrap();
        let mut line = String::new();
        assert_ne!(read.read_line(&mut line).await.unwrap(), 0);
        let _: Value = serde_json::from_str(&line).unwrap();
    }
    assert_eq!(take(&root), expected);
    cancel.cancel();
    task.await.unwrap();
}

#[tokio::test]
async fn socket_handoff_delivers_canonical_redacted_content() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = Arc::new(noko_clock::SystemClock);
    let db =
        noko_orchestrator::db::open(&root.join("bot/orchestrator.sqlite"), clock.as_ref()).unwrap();
    let store = noko_orchestrator::knowledge_bot::ResearchThreadStore::new(
        db,
        clock,
        noko_redact::Redactor::new(),
    )
    .unwrap();
    let thread = store.create(&"topic:example".parse().unwrap()).unwrap();
    store
        .append(
            thread,
            noko_orchestrator::knowledge_bot::TurnRole::User,
            "hello synthetic-secret",
            &[],
            None,
        )
        .unwrap();
    let dir = root.join("sessions");
    noko_fsafe::ensure_private_dir(&dir, &Default::default()).unwrap();
    let monitor_store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&dir).unwrap(),
    ));
    let cancel = CancellationToken::new();
    let state = Arc::new(ServeState {
        monitor_store,
        monitor_notifier: None,
        execution: Arc::new(
            crate::composition::execution_factory::RequestExecutionFactory {
                registry: noko_plugin::invocation::PluginInvocationRegistry::new(),
                api_url: None,
            },
        ),
        cancel: cancel.clone(),
        profile_root: None,
        app_root: root.clone(),
        project_root: root.clone(),
    });
    let mut redactor = noko_redact::Redactor::new();
    redactor.register_secret("synthetic-secret");
    let handoff = Arc::new(HandoffService::new(root, redactor));
    let received = Arc::new(Mutex::new(Vec::new()));
    handoff
        .registry
        .register_capture("session", received.clone())
        .await;
    let (client, server) = UnixStream::pair().unwrap();
    let task_cancel = cancel.clone();
    let task = tokio::spawn(async move {
        connection(server, &task_cancel, |line| {
            let state = state.clone();
            let cancel = task_cancel.clone();
            let handoff = handoff.clone();
            async move { request(&line, "synthetic-token", &state, &cancel, &handoff).await }
        })
        .await;
    });
    let (read, mut write) = client.into_split();
    let mut bytes = serde_json::to_vec(&json!({"token":"synthetic-token", "op":"tui.handoff", "args":{"target":"session", "thread_ref":thread.to_string()}})).unwrap();
    bytes.push(b'\n');
    write.write_all(&bytes).await.unwrap();
    let mut line = String::new();
    BufReader::new(read).read_line(&mut line).await.unwrap();
    let result: Value = serde_json::from_str(&line).unwrap();
    assert_eq!(result["ok"], true);
    {
        let contents = received.lock().unwrap();
        assert_eq!(contents.len(), 1);
        assert!(contents[0].contains("hello"));
        assert!(!contents[0].contains("synthetic-secret"));
    }
    cancel.cancel();
    task.await.unwrap();
}

#[tokio::test]
async fn socket_handoff_reaches_real_confined_executor() {
    use noko_ai_agents::{
        core::*,
        driver::acp_external::{AcpBackend, ConfinedAcpExecutor},
        executor::{BoxFuture, ClientHandle, EventSink, Executor},
    };
    use noko_tui::delegator::SandboxCaps;
    use std::os::unix::fs::PermissionsExt;
    struct Client;
    impl ClientHandle for Client {
        fn request_permission(
            &self,
            _: CancellationToken,
            _: PermissionPrompt,
        ) -> BoxFuture<'_, PermissionDecision> {
            Box::pin(async { PermissionDecision::Cancelled })
        }
    }
    struct Sink;
    impl EventSink for Sink {
        fn emit(&self, _: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
            Box::pin(async { Ok(()) })
        }
    }
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let launcher = root.join("agent");
    std::fs::write(
        &launcher,
        r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new': result = {'sessionId': 'test-session'}
    elif method == 'session/prompt':
        open('received', 'w').write(msg['params']['prompt'][0]['text'])
        result = {'stopReason': 'end_turn'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
"##,
    )
    .unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let clock = Arc::new(noko_clock::SystemClock);
    let db =
        noko_orchestrator::db::open(&root.join("bot/orchestrator.sqlite"), clock.as_ref()).unwrap();
    let store = noko_orchestrator::knowledge_bot::ResearchThreadStore::new(
        db,
        clock.clone(),
        noko_redact::Redactor::new(),
    )
    .unwrap();
    let topic = "topic:example".parse().unwrap();
    let thread = store.create(&topic).unwrap();
    let other = store.create(&topic).unwrap();
    store
        .append(
            thread,
            noko_orchestrator::knowledge_bot::TurnRole::User,
            "hello synthetic-secret",
            &[],
            None,
        )
        .unwrap();
    let mut redactor = noko_redact::Redactor::new();
    redactor.register_secret("synthetic-secret");
    let handoff = Arc::new(HandoffService::new(root.clone(), redactor));
    let caps = SandboxCaps::default();
    let registrar = Arc::new(acp_registry::ExecutorRegistrar {
        registry: handoff.registry.clone(),
        host: caps,
        topic: caps,
        requested: caps,
    });
    let executor = ConfinedAcpExecutor::new(AcpBackend::Cursor, launcher, root.clone(), clock)
        .unwrap()
        .with_handoff_registrar(registrar);
    let config = SessionConfig {
        vendor: Vendor::CursorAcp,
        protocol_version: "1.0".into(),
        model: None,
        system_prompt: None,
        working_dir: None,
        executable: None,
        arguments: vec![],
        env: EnvMap::new(),
        extra_env: ChildEnvironment::new(),
        base_url: None,
        provider_name: None,
        api_key_env: None,
        effort: None,
        web_search: false,
        tool_policy_preset: None,
        permissions: PermissionMode::None,
        mcp_servers: vec![],
        vendor_session_id: None,
        session_reuse: false,
        retry: RetryPolicy {
            max_attempts: 1,
            initial_delay_ms: 0,
            max_delay_ms: 0,
        },
        cursor_api: None,
        codex_auth_coordination: AuthCoordinationPolicy::default(),
    };
    let mut session = executor
        .open_session(config.clone(), Arc::new(Client))
        .await
        .unwrap();
    assert!(handoff.registry.contains("test-session").await);
    let sessions = root.join("sessions");
    noko_fsafe::ensure_private_dir(&sessions, &Default::default()).unwrap();
    let state = Arc::new(ServeState {
        monitor_store: Arc::new(noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&sessions).unwrap(),
        )),
        monitor_notifier: None,
        execution: Arc::new(
            crate::composition::execution_factory::RequestExecutionFactory {
                registry: noko_plugin::invocation::PluginInvocationRegistry::new(),
                api_url: None,
            },
        ),
        cancel: CancellationToken::new(),
        profile_root: None,
        app_root: root.clone(),
        project_root: root.clone(),
    });
    let cancel = CancellationToken::new();
    let (client, server) = UnixStream::pair().unwrap();
    let task = {
        let handoff = handoff.clone();
        let cancel = cancel.clone();
        tokio::spawn(async move {
            connection(server, &cancel, |line| {
                let state = state.clone();
                let handoff = handoff.clone();
                let cancel = cancel.clone();
                async move { request(&line, "token", &state, &cancel, &handoff).await }
            })
            .await;
        })
    };
    let (read, mut write) = client.into_split();
    let mut read = BufReader::new(read);
    let request_line = |thread: String| {
        format!(
            "{}\n",
            json!({"token":"token", "op":"tui.handoff", "args":{"target":"test-session", "thread_ref":thread}})
        )
    };
    write
        .write_all(request_line(thread.to_string()).as_bytes())
        .await
        .unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(10), async {
        while !handoff.registry.handoff_waiting("test-session") {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    session
        .prompt(
            CancellationToken::new(),
            TurnInput {
                prompt: "original".into(),
                images: vec![],
                output_schema: None,
                model_override: None,
                effort_override: None,
            },
            &Sink,
        )
        .await
        .unwrap();
    let mut line = String::new();
    read.read_line(&mut line).await.unwrap();
    assert_eq!(serde_json::from_str::<Value>(&line).unwrap()["ok"], true);
    let received = std::fs::read_to_string(root.join("received")).unwrap();
    assert!(received.contains("hello"));
    assert!(!received.contains("synthetic-secret"));
    write
        .write_all(request_line(other.to_string()).as_bytes())
        .await
        .unwrap();
    line.clear();
    read.read_line(&mut line).await.unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(&line).unwrap()["error"],
        "HANDOFF_INVALID_THREAD"
    );
    session.close().await.unwrap();
    assert!(!handoff.registry.contains("test-session").await);
    write
        .write_all(request_line(thread.to_string()).as_bytes())
        .await
        .unwrap();
    line.clear();
    read.read_line(&mut line).await.unwrap();
    assert!(
        serde_json::from_str::<Value>(&line).unwrap()["error"]
            .as_str()
            .unwrap()
            .starts_with("HANDOFF_NO_SESSION")
    );
    let mut session = executor
        .open_session(config, Arc::new(Client))
        .await
        .unwrap();
    session
        .prompt(
            CancellationToken::new(),
            TurnInput {
                prompt: "already started".into(),
                images: vec![],
                output_schema: None,
                model_override: None,
                effort_override: None,
            },
            &Sink,
        )
        .await
        .unwrap();
    for id in [thread, other] {
        write
            .write_all(request_line(id.to_string()).as_bytes())
            .await
            .unwrap();
        line.clear();
        read.read_line(&mut line).await.unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&line).unwrap()["error"],
            "HANDOFF_BUSY"
        );
    }
    session.close().await.unwrap();
    cancel.cancel();
    task.await.unwrap();
}
