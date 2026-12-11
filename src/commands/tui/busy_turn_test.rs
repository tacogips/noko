//! Embedded host controls remain available while the bot host's model turn is blocked.
use super::*;
use noko_orchestrator::{
    caps::{LaunchDigest, WorkflowOrigin},
    inbox::{Inbox, InboxCommand},
    launcher::{BoxFuture, StructuredTurn, TurnError, TurnRunner},
    state::{DroneRecord, DroneState, DroneStore, Placement},
};
use noko_tui::bridge::{HostCommand, HostEvent};
use std::{sync::Arc, time::Duration};

#[derive(Default)]
struct BlockingTurn {
    entered: tokio::sync::Notify,
    release: tokio::sync::Notify,
}

impl TurnRunner for BlockingTurn {
    fn run_structured(
        &self,
        _turn: StructuredTurn,
    ) -> BoxFuture<'_, Result<serde_json::Value, TurnError>> {
        Box::pin(async move {
            self.entered.notify_one();
            self.release.notified().await;
            Ok(
                serde_json::json!({"kind":"Question","archetype":null,"workflow_hint":null,"generate":false,"followup_of":[],"needs_mutation":false}),
            )
        })
    }
}

#[tokio::test]
async fn embedded_cancel_records_intent_while_model_call_is_blocked() {
    let temporary_home = test_short_socket::home();
    let home = temporary_home.path().canonicalize().unwrap();
    let ctx = Composition {
        parity_overrides: Default::default(),
        env: [
            ("PATH".into(), "/usr/bin:/bin".into()),
            ("HOME".into(), home.to_string_lossy().into_owned()),
        ]
        .into_iter()
        .collect(),
        home: home.clone(),
        cwd: home.clone(),
        app_root: home.join(".noko/nokoapp"),
        executable: std::env::current_exe().unwrap(),
    };
    let cancel = CancellationToken::new();
    let (mut ui, worker) = connect_embedded(&ctx, cancel.clone()).await.unwrap();
    let runner = Arc::new(BlockingTurn::default());
    let bot_cancel = CancellationToken::new();
    let bot = crate::composition::bots::BotHost::start_with_turn_runner(
        &ctx,
        None,
        crate::composition::bots::HostMode::Persistent,
        bot_cancel.clone(),
        Some(runner.clone()),
    )
    .await
    .unwrap();
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let db_path = ctx.app_root.join("bot/orchestrator.sqlite");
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

    let inbox = Inbox::new(open(), clock.clone()).unwrap();
    inbox
        .submit(
            "busy-turn",
            &InboxCommand::Send(noko_orchestrator::inbox::SendInstruction {
                text: "inspect the project".into(),
                topic: None,
                workflow_hint: None,
                after: vec![],
                placement: noko_orchestrator::inbox::Placement::Local,
                detach: false,
                cwd: None,
            }),
        )
        .unwrap();
    tokio::time::timeout(Duration::from_secs(10), runner.entered.notified())
        .await
        .unwrap();
    ui.try_send(HostCommand::CancelDrone {
        drone_id: drone.id.to_string(),
    })
    .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match ui.latest() {
                HostEvent::ControlResult(Ok(_)) => break,
                HostEvent::ControlResult(Err(error)) => panic!("host rejected cancel: {error}"),
                _ => tokio::time::sleep(Duration::from_millis(10)).await,
            }
        }
    })
    .await
    .unwrap();
    assert!(!bot.is_finished());
    assert_eq!(
        store.get(drone.id).unwrap().unwrap().state,
        DroneState::Cancelling
    );
    // The cancellation response means the host committed both state and intent.
    let found = (1_i64..=10).any(|id| {
        inbox
            .get(id.try_into().unwrap())
            .unwrap()
            .is_some_and(|item| item.command == InboxCommand::Cancel { drone: drone.id })
    });
    assert!(found, "durable cancellation intent was not found");
    runner.release.notify_one();
    bot_cancel.cancel();
    tokio::time::timeout(Duration::from_secs(10), bot.join())
        .await
        .unwrap()
        .unwrap();
    cancel.cancel();
    tokio::time::timeout(Duration::from_secs(10), worker)
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn embedded_intervention_publishes_message_and_fences_stale_epoch() {
    use noko_session::{
        ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus, StepExecution,
    };
    use noko_tui::bridge::{ManualAction, ManualControl};
    use noko_workflow::model::{NodeId, StepId, WorkflowId};

    let temporary_home = test_short_socket::home();
    let home = temporary_home.path().canonicalize().unwrap();
    let ctx = Composition {
        parity_overrides: Default::default(),
        env: Default::default(),
        home: home.clone(),
        cwd: home.clone(),
        app_root: home.join(".noko/nokoapp"),
        executable: std::env::current_exe().unwrap(),
    };
    let cancel = CancellationToken::new();
    let (mut ui, worker) = connect_embedded(&ctx, cancel.clone()).await.unwrap();
    let dir = noko_app_core::paths::HostPaths {
        app_root: ctx.app_root.clone(),
    }
    .sessions_store_dir();
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&dir).unwrap(),
    );
    let id = SessionId::new("tui-intervention").unwrap();
    let now = chrono::Utc::now();
    let step = StepId::new("step").unwrap();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(step.clone()),
        created_at: now,
        updated_at: now,
        executions: vec![StepExecution {
            execution_id: ExecutionId::new("execution").unwrap(),
            step_id: step,
            node_id: NodeId::new("node").unwrap(),
            attempt: 1,
            status: ExecutionStatus::Running,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: serde_json::json!({}),
            accepted_output: None,
            output_digest: None,
            started_at: now,
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: serde_json::json!({}),
        }],
        messages: vec![],
        variables: serde_json::json!({}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
    };
    store
        .create_owned_snapshot(&snapshot, "owner", "workflow")
        .unwrap();
    let epoch = u64::try_from(store.acquire_monitor(&id).unwrap().unwrap().epoch).unwrap();
    store.record_serve_admission(&id).unwrap();
    let request = |epoch| {
        HostCommand::ManualControl(ManualControl {
            session_id: id.as_str().to_owned(),
            epoch,
            action: ManualAction::Intervene,
        })
    };
    ui.try_send(request(epoch)).unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match ui.latest() {
                HostEvent::ControlResult(Ok(_)) => break,
                HostEvent::ControlResult(Err(error)) => panic!("intervention rejected: {error}"),
                _ => tokio::time::sleep(Duration::from_millis(10)).await,
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(store.manager_messages(&id, "owner").unwrap().len(), 1);
    ui.try_send(HostCommand::Refresh).unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if matches!(ui.latest(), HostEvent::Snapshot { monitors, .. }
                if monitors.as_array().unwrap().iter().any(|m| m["session_id"] == id.as_str() && m["intervention_count"] == 1)) { break; }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }).await.unwrap();
    ui.try_send(request(epoch - 1)).unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match ui.latest() {
                HostEvent::ControlResult(Err(_)) => break,
                HostEvent::ControlResult(Ok(_)) => panic!("stale epoch accepted"),
                _ => tokio::time::sleep(Duration::from_millis(10)).await,
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(store.manager_messages(&id, "owner").unwrap().len(), 1);

    // Clear the previous result before checking the local serve's system principal.
    ui.try_send(HostCommand::Refresh).unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if matches!(ui.latest(), HostEvent::Snapshot { .. }) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    ui.try_send(HostCommand::ManualControl(ManualControl {
        session_id: id.as_str().to_owned(),
        epoch: epoch - 1,
        action: ManualAction::CancelAndDrain,
    }))
    .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match ui.latest() {
                HostEvent::ControlResult(Err(error)) => {
                    assert!(
                        !error.contains("confirmed-drain control are unavailable"),
                        "embedded host lost its system principal: {error}"
                    );
                    break;
                }
                HostEvent::ControlResult(Ok(_)) => panic!("stale drain epoch accepted"),
                _ => tokio::time::sleep(Duration::from_millis(10)).await,
            }
        }
    })
    .await
    .unwrap();
    cancel.cancel();
    tokio::time::timeout(Duration::from_secs(10), worker)
        .await
        .unwrap()
        .unwrap();
}

#[cfg(test)]
mod test_short_socket {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/support/short_socket.rs"
    ));
}
