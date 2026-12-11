use super::*;
use tokio::io::{AsyncBufReadExt, BufReader};

#[tokio::test]
async fn handoff_dispatch_fails_closed_without_registered_client() {
    let root = std::path::Path::new("/");
    let response = tui_dispatch(
        "tui.handoff",
        &json!({"thread_ref": "thread-1", "target": "codex", "text": "untrusted"}),
        root,
        root,
    )
    .await
    .unwrap();
    assert_eq!(response["ok"], false);
    assert_eq!(
        response["error"],
        "HANDOFF_NO_SESSION: no confined ACP client registered"
    );
}

#[tokio::test]
async fn tui_sandbox_ceiling_persists_narrowing_and_rejects_widening() {
    use noko_app_core::sandbox_policy::{PluginBinaryTier, SandboxPluginBinaryPolicy};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let narrowed = SandboxPluginBinaryPolicy {
        max_tier: Some(PluginBinaryTier::Read),
        ..Default::default()
    };
    let accepted = tui_dispatch(
        "tui.set_sandbox_ceiling",
        &serde_json::to_value(narrowed).unwrap(),
        &root,
        &root,
    )
    .await
    .unwrap();
    assert_eq!(accepted["ok"], true);
    let rejected = tui_dispatch(
        "tui.set_sandbox_ceiling",
        &serde_json::to_value(SandboxPluginBinaryPolicy::default()).unwrap(),
        &root,
        &root,
    )
    .await
    .unwrap();
    assert_eq!(rejected["ok"], false);
    assert!(
        rejected["error"]
            .as_str()
            .unwrap()
            .contains("cannot be widened")
    );
}

#[tokio::test]
async fn tui_plugin_dispatch_reports_distinct_fail_closed_reasons() {
    use noko_app_core::tui_bridge::PluginRequest;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    for (request, code) in [
        (
            PluginRequest::Install {
                id: "synthetic-plugin".into(),
            },
            "invalid host application root",
        ),
        (
            PluginRequest::RunPinned {
                id: "synthetic-plugin".into(),
                action: "read".into(),
            },
            "invalid host application root",
        ),
    ] {
        let response = tui_dispatch(
            "tui.plugin",
            &serde_json::to_value(request).unwrap(),
            &root,
            &root,
        )
        .await
        .unwrap();
        assert_eq!(response["ok"], false);
        assert!(response["error"].as_str().unwrap().starts_with(code));
    }
}

#[test]
fn tui_drone_snapshot_reads_empty_host_store() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let snapshot = tui_drones(&path).unwrap();
    assert_eq!(snapshot, json!([]));
}

#[tokio::test]
async fn tui_task_snapshot_reads_host_store() {
    use noko_tasks::{CreateWorkItem, KanbanStatus, TaskStore, WorkItemKind};
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    assert_eq!(
        crate::composition::instances::tui_snapshot::tasks(&path).unwrap(),
        json!([])
    );
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let store = noko_tasks::SqliteTaskStore::open(&path.join("tasks/tasks.sqlite"), clock).unwrap();
    store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "Synthetic task".into(),
            parent: None,
            status: KanbanStatus::Todo,
        })
        .unwrap();
    let result = tui_dispatch("tui.tasks", &Value::Null, &path, &path)
        .await
        .unwrap();
    assert_eq!(result["result"][0]["item"]["title"], "Synthetic task");
    assert_eq!(result["result"][0]["item"]["status"], "Todo");
}

#[tokio::test]
async fn tui_workflows_reads_project_scope_from_configured_root() {
    let root = tempfile::tempdir().unwrap();
    let base = root.path().canonicalize().unwrap();
    let project = base.join("project");
    let app = base.join("app");
    let workflow = project.join(".noko/workflows/example");
    std::fs::create_dir_all(&workflow).unwrap();
    std::fs::copy(
        concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/drones/complete/workflow.json"
        ),
        workflow.join("workflow.json"),
    )
    .unwrap();
    let result = tui_dispatch("tui.workflows", &Value::Null, &app, &project)
        .await
        .unwrap();
    assert_eq!(result["ok"], true);
    assert_eq!(result["result"][0]["id"], "example");
    assert_ne!(result["result"][0]["digest"], "");
    assert_eq!(tui_workflows(&app, &app), json!([]));
}

#[tokio::test]
async fn tui_workflows_returns_verified_history_diff() {
    use noko_registry::{
        catalog::{Catalog, WorkflowQuery, WorkflowScope},
        mutable::MutableRegistry,
        service::RegistryService,
    };
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let app = root.join("app");
    let project = root.join("project");
    let source = root.join("source");
    std::fs::create_dir_all(&source).unwrap();
    std::fs::create_dir_all(&project).unwrap();
    std::fs::create_dir_all(app.join("tmp")).unwrap();
    let definition = source.join("workflow.json");
    std::fs::write(&definition, br#"{"id":"example","nodes":[]}"#).unwrap();
    let home = app.join("workflows");
    let state = home.join("temporary-workflows/.registry-state");
    for path in [
        state.clone(),
        state.join("locks"),
        state.join("transactions"),
    ] {
        noko_fsafe::ensure_private_dir(&path, &Default::default()).unwrap();
    }
    let registry = MutableRegistry::with_history_home(
        home.join("temporary-workflows"),
        app.join("tmp"),
        app.clone(),
    );
    registry
        .register("example", &source, None, &|_| true)
        .unwrap();
    let catalog = Catalog::new(project.clone(), home, registry.clone());
    let service = RegistryService::with_catalog(registry.clone(), catalog);
    let query = WorkflowQuery {
        name: "example".into(),
        scope: WorkflowScope::Auto,
        origin_id: None,
        include_deactivated: false,
    };
    for description in ["first", "second"] {
        std::fs::write(
            &definition,
            format!(r#"{{"id":"example","description":"{description}","nodes":[]}}"#),
        )
        .unwrap();
        let revision = registry
            .open("example", &|_| true)
            .unwrap()
            .definition_revision;
        service
            .update(&query, &revision, &source, &|_| true)
            .unwrap();
    }
    let response = tui_dispatch("tui.workflows", &Value::Null, &app, &project)
        .await
        .unwrap();
    let diff = &response["result"][0]["diff"];
    assert!(diff["from"].as_str().is_some());
    assert!(diff["to"].as_str().is_some());
    let text = diff["text"].as_str().unwrap();
    assert!(text.contains("- workflow.json"));
    assert!(text.contains("+ workflow.json"));
}

#[test]
fn tui_cancel_rejects_invalid_and_unknown_drone_ids() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    assert_eq!(
        tui_cancel_drone(&path, &json!({"drone_id": "not-a-uuid"})),
        Err("invalid drone id".into())
    );
    assert_eq!(
        tui_cancel_drone(
            &path,
            &json!({"drone_id": "018f0000-0000-7000-8000-000000000001"})
        ),
        Err("drone not found".into())
    );
}

#[tokio::test]
async fn tui_host_rejects_unknown_control_targets_and_decisions() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let answer = tui_dispatch(
        "tui.answer",
        &json!({
            "drone_id": "018f0000-0000-7000-8000-000000000001",
            "request_id": "question-1", "option": "yes"
        }),
        &path,
        &path,
    )
    .await
    .unwrap();
    assert_eq!(answer["ok"], false);
    assert_eq!(answer["error"], "drone not found");
    let approval = tui_dispatch(
        "tui.approve",
        &json!({
            "proposal_id": "018f0000-0000-7000-8000-000000000001",
            "decision": "unexpected"
        }),
        &path,
        &path,
    )
    .await
    .unwrap();
    assert_eq!(approval["ok"], false);
    assert_eq!(approval["error"], "invalid proposal decision");
}

#[test]
fn tui_cancel_records_intent_and_enqueues_control() {
    use noko_orchestrator::{
        caps::{LaunchDigest, WorkflowOrigin},
        inbox::{Inbox, InboxCommand},
        state::{DroneRecord, DroneState, DroneStore, Placement},
    };
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let db_path = path.join("bot/orchestrator.sqlite");
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let open = || noko_orchestrator::db::open(&db_path, clock.as_ref()).unwrap();
    let store = DroneStore::new(open(), clock.clone(), noko_redact::Redactor::new());
    let drone = DroneRecord {
        id: "018f0000-0000-7000-8000-000000000001".parse().unwrap(),
        topic: "topic:test".parse().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        state: DroneState::Running,
        placement: Placement::Local,
        origin: WorkflowOrigin::Registered,
        launch_digest: LaunchDigest("0".repeat(64)),
        output_ref: None,
        followups: vec![],
        worktree: None,
        created_at: String::new(),
        updated_at: String::new(),
    };
    store.create(&drone).unwrap();
    let id = tui_cancel_drone(&path, &json!({"drone_id": drone.id.to_string()})).unwrap();
    assert_eq!(
        store.get(drone.id).unwrap().unwrap().state,
        DroneState::Cancelling
    );
    let inbox = Inbox::new(open(), clock).unwrap();
    assert_eq!(
        inbox.get(id.try_into().unwrap()).unwrap().unwrap().command,
        InboxCommand::Cancel { drone: drone.id }
    );
}

#[tokio::test]
async fn tui_cancel_is_dispatched_while_synthetic_turn_is_busy() {
    let (started, ready) = tokio::sync::oneshot::channel();
    let (release, waiting) = tokio::sync::oneshot::channel::<()>();
    let turn = tokio::spawn(async move {
        let _ = started.send(());
        let _ = waiting.await;
    });
    ready.await.unwrap();
    // Exercise the real host cancellation path and its durable inbox while
    // the simulated model turn is still blocked on its separate queue.
    tui_cancel_records_intent_and_enqueues_control();
    assert!(!turn.is_finished());
    release.send(()).unwrap();
    turn.await.unwrap();
}

#[tokio::test]
async fn retains_partial_pipelined_request_when_first_finishes() {
    let (server, mut client) = UnixStream::pair().unwrap();
    let cancel = CancellationToken::new();
    let (release, receiver) = tokio::sync::oneshot::channel();
    let (started, started_receiver) = tokio::sync::oneshot::channel();
    let (observed, observed_receiver) = tokio::sync::oneshot::channel();
    let mut receiver = Some(receiver);
    let mut started = Some(started);
    let mut observed = Some(observed);
    let task = tokio::spawn(async move {
        connection_observed(
            server,
            &cancel,
            |line| {
                let receiver = receiver.take();
                if let Some(started) = started.take() {
                    let _ = started.send(());
                }
                async move {
                    if let Some(receiver) = receiver {
                        let _ = receiver.await;
                    }
                    json!(String::from_utf8(line).unwrap().trim())
                }
            },
            |buffered| {
                if buffered == b"sec"
                    && let Some(observed) = observed.take()
                {
                    let _ = observed.send(());
                }
            },
        )
        .await;
    });
    client.write_all(b"first\n").await.unwrap();
    started_receiver.await.unwrap();
    client.write_all(b"sec").await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(2), observed_receiver)
        .await
        .expect("server did not buffer the pipelined bytes")
        .unwrap();
    release.send(()).unwrap();
    let (read, mut write) = client.into_split();
    let mut read = BufReader::new(read);
    let mut line = String::new();
    read.read_line(&mut line).await.unwrap();
    assert_eq!(line, "\"first\"\n");
    write.write_all(b"ond\n").await.unwrap();
    line.clear();
    tokio::time::timeout(std::time::Duration::from_secs(2), read.read_line(&mut line))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(line, "\"second\"\n");
    drop(write);
    task.await.unwrap();
}

#[tokio::test]
async fn disconnect_cancels_running_request_after_pipelined_bytes() {
    let (server, mut client) = UnixStream::pair().unwrap();
    let cancel = CancellationToken::new();
    let (started, receiver) = tokio::sync::oneshot::channel();
    let mut started = Some(started);
    let task = tokio::spawn(async move {
        connection(server, &cancel, |_| {
            let started = started.take();
            async move {
                if let Some(started) = started {
                    let _ = started.send(());
                }
                std::future::pending::<Value>().await
            }
        })
        .await;
    });
    client.write_all(b"first\nsecond\n").await.unwrap();
    receiver.await.unwrap();
    drop(client);
    tokio::time::timeout(std::time::Duration::from_secs(2), task)
        .await
        .expect("connection did not observe EOF")
        .unwrap();
}

#[tokio::test]
async fn disconnect_cancels_running_request_with_full_pipeline_buffer() {
    let (server, mut client) = UnixStream::pair().unwrap();
    let cancel = CancellationToken::new();
    let (started, receiver) = tokio::sync::oneshot::channel();
    let mut started = Some(started);
    let task = tokio::spawn(async move {
        connection(server, &cancel, |_| {
            let started = started.take();
            async move {
                if let Some(started) = started {
                    let _ = started.send(());
                }
                std::future::pending::<Value>().await
            }
        })
        .await;
    });
    client.write_all(b"first\n").await.unwrap();
    receiver.await.unwrap();
    let mut next = vec![b'x'; MAX_LINE];
    *next.last_mut().unwrap() = b'\n';
    client.write_all(&next).await.unwrap();
    drop(client);
    tokio::time::timeout(std::time::Duration::from_secs(2), task)
        .await
        .expect("connection did not observe EOF with a full buffer")
        .unwrap();
}
