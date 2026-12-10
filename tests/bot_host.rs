use noko::composition::{
    Composition,
    bots::{BotHost, BotHostError, HostMode, submit_or_host},
};
use noko_orchestrator::{
    db,
    inbox::{Inbox, InboxCommand, InboxStatus},
};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

fn context() -> (tempfile::TempDir, Composition) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let ctx = Composition {
        parity_overrides: Default::default(),
        env: [
            ("PATH".into(), "/usr/bin:/bin".into()),
            ("HOME".into(), root.to_string_lossy().into_owned()),
        ]
        .into_iter()
        .collect(),
        home: root.clone(),
        cwd: root.clone(),
        app_root: root.join("app"),
        executable: root.join("noko"),
    };
    (temp, ctx)
}
#[tokio::test]
async fn missing_git_has_explicit_error() {
    let (_temp, mut ctx) = context();
    ctx.env
        .insert("PATH".into(), ctx.home.to_string_lossy().into_owned());
    let error =
        match BotHost::start(&ctx, None, HostMode::Ephemeral, CancellationToken::new()).await {
            Ok(_) => panic!("host unexpectedly started without Git"),
            Err(error) => error,
        };
    assert!(error.to_string().contains("git not found in PATH"));
}
fn inbox(ctx: &Composition) -> Inbox {
    let clock = ctx.clock();
    Inbox::new(
        db::open(
            &ctx.app_root.join("bot/orchestrator.sqlite"),
            clock.as_ref(),
        )
        .unwrap(),
        clock,
    )
    .unwrap()
}
fn command() -> InboxCommand {
    InboxCommand::ResearchClose {
        thread: "018f0000-0000-7000-8000-000000000001".parse().unwrap(),
    }
}
#[tokio::test]
async fn ephemeral_host_exits_when_idle() {
    let (_temp, ctx) = context();
    let host = BotHost::start(&ctx, None, HostMode::Ephemeral, CancellationToken::new())
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(10), host.join())
        .await
        .unwrap()
        .unwrap();
    assert!(!noko_orchestrator::host::is_host_running(&ctx.app_root).unwrap());
}
#[tokio::test]
async fn two_hosts_cannot_run() {
    let (_temp, ctx) = context();
    let cancel = CancellationToken::new();
    let host = BotHost::start(&ctx, None, HostMode::Persistent, cancel.clone())
        .await
        .unwrap();
    assert!(matches!(
        BotHost::start(&ctx, None, HostMode::Persistent, CancellationToken::new()).await,
        Err(BotHostError::HostAlreadyRunning)
    ));
    cancel.cancel();
    host.join().await.unwrap();
}
#[tokio::test]
async fn persistent_host_detected_and_used_by_submit() {
    let (_temp, ctx) = context();
    let cancel = CancellationToken::new();
    let host = BotHost::start(&ctx, None, HostMode::Persistent, cancel.clone())
        .await
        .unwrap();
    let (id, started) = submit_or_host(&ctx, command()).await.unwrap();
    assert!(started.is_none());
    assert!(matches!(
        inbox(&ctx)
            .await_result(id, Duration::from_secs(10))
            .await
            .unwrap(),
        InboxStatus::Failed { .. }
    ));
    cancel.cancel();
    host.join().await.unwrap();
}

#[tokio::test]
async fn persistent_host_rejects_budgeted_send_before_unmetered_launch() {
    use noko_orchestrator::inbox::{Placement, SendInstruction};

    let (_temp, ctx) = context();
    let cancel = CancellationToken::new();
    let host = BotHost::start(&ctx, None, HostMode::Persistent, cancel.clone())
        .await
        .unwrap();
    let inbox = inbox(&ctx);
    let drone = "018f0000-0000-7000-8000-000000000001".parse().unwrap();
    let command = InboxCommand::Send(SendInstruction {
        text: "budgeted worker".into(),
        topic: None,
        workflow_hint: None,
        after: vec![],
        placement: Placement::Local,
        detach: true,
        cwd: None,
    });
    let item = noko_tasks::WorkItemId("018f0000-0000-7000-8000-000000000002".parse().unwrap());
    let id = inbox
        .accept_budgeted_task_dispatch(&item, 1, drone, &command, 10)
        .unwrap();
    let status = inbox
        .await_result(id, Duration::from_secs(10))
        .await
        .unwrap();
    assert!(
        matches!(status, InboxStatus::Failed { error } if error == "budgeted task launch unavailable")
    );
    cancel.cancel();
    host.join().await.unwrap();
}

#[tokio::test]
async fn detached_submission_never_starts_ephemeral_host() {
    use noko_orchestrator::inbox::{Placement, SendInstruction};
    let (_temp, ctx) = context();
    let command = InboxCommand::Send(SendInstruction {
        text: "inspect".into(),
        topic: None,
        workflow_hint: None,
        after: vec![],
        placement: Placement::Local,
        detach: true,
        cwd: None,
    });
    let error = match submit_or_host(&ctx, command).await {
        Ok(_) => panic!("detached submission unexpectedly succeeded"),
        Err(error) => error,
    };
    assert!(
        error
            .to_string()
            .contains("detach requires a persistent host")
    );
    assert!(!noko_orchestrator::host::is_host_running(&ctx.app_root).unwrap());
    assert!(!ctx.app_root.join("bot/orchestrator.sqlite").exists());
}
#[cfg(unix)]
#[tokio::test]
async fn default_persona_created_private() {
    use std::os::unix::fs::PermissionsExt;
    let (_temp, ctx) = context();
    let host = BotHost::start(&ctx, None, HostMode::Ephemeral, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(
        std::fs::metadata(ctx.app_root.join("bot/persona.toml"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    host.join().await.unwrap();
}
#[tokio::test]
async fn host_reconcile_on_start() {
    let (_temp, ctx) = context();
    let guard = noko_orchestrator::host::BotHostLease::try_acquire(&ctx.app_root)
        .unwrap()
        .unwrap();
    let inbox = inbox(&ctx);
    use noko_orchestrator::{
        inbox::{Placement, SendInstruction},
        launcher::testing::ScriptedTurnRunner,
    };
    use std::sync::Arc;
    let send = InboxCommand::Send(SendInstruction {
        text: "Explain the project".into(),
        topic: None,
        workflow_hint: None,
        after: Vec::new(),
        placement: Placement::Local,
        detach: false,
        cwd: None,
    });
    let ids: Vec<_> = (0..4)
        .map(|i| inbox.submit(&format!("recovery-{i}"), &send).unwrap())
        .collect();
    let completed = inbox.claim_next(guard.host_id()).unwrap().unwrap();
    inbox
        .complete(
            completed.id,
            guard.host_id(),
            &serde_json::json!({"previous": true}),
        )
        .unwrap();
    assert_eq!(
        inbox.claim_next(guard.host_id()).unwrap().unwrap().id,
        ids[1]
    );
    assert_eq!(
        inbox.claim_next(guard.host_id()).unwrap().unwrap().id,
        ids[2]
    );
    drop(guard);
    let runner = Arc::new(ScriptedTurnRunner::default());
    for _ in 0..3 {
        runner.results.lock().unwrap().push_back(Ok(serde_json::json!({"kind":"Question","archetype":null,"workflow_hint":null,"generate":false,"followup_of":[],"needs_mutation":false})));
    }
    let host = BotHost::start_with_turn_runner(
        &ctx,
        None,
        HostMode::Ephemeral,
        CancellationToken::new(),
        Some(runner.clone()),
    )
    .await
    .unwrap();
    host.join().await.unwrap();
    assert!(
        matches!(inbox.get(ids[0]).unwrap().unwrap().status, InboxStatus::Done { result_json } if result_json == serde_json::json!({"previous": true}))
    );
    for id in &ids[1..] {
        assert!(matches!(
            inbox.get(*id).unwrap().unwrap().status,
            InboxStatus::Done { .. }
        ));
    }
    assert_eq!(runner.inputs.lock().unwrap().len(), 3);
}

#[tokio::test]
async fn ephemeral_host_runs_send_to_completion() {
    use noko_orchestrator::{
        inbox::{Placement, SendInstruction},
        launcher::testing::ScriptedTurnRunner,
    };
    use std::sync::Arc;
    let (_temp, ctx) = context();
    noko_fsafe::ensure_private_dir(&ctx.app_root.join("bot"), &Default::default()).unwrap();
    noko_orchestrator::persona::Persona::write_default(ctx.app_root.join("bot/persona.toml"))
        .unwrap();
    std::fs::write(
        ctx.app_root.join("bot/persona.toml"),
        "context_window_tokens = 200\ndefault_model = \"test-model\"\n",
    )
    .unwrap();
    let scenario = ctx.cwd.join("scenario.json");
    std::fs::write(
        &scenario,
        r#"{"mode":"strict","nodes":{"agent":[{"output":{"answer":"done"}}]}}"#,
    )
    .unwrap();
    let runner = Arc::new(ScriptedTurnRunner::default());
    runner.results.lock().unwrap().push_back(Ok(serde_json::json!({"kind":"Task","archetype":"readonly-qa","workflow_hint":null,"generate":false,"followup_of":[],"needs_mutation":false})));
    runner.results.lock().unwrap().push_back(Ok(serde_json::json!({"kind":"Question","archetype":null,"workflow_hint":null,"generate":false,"followup_of":[],"needs_mutation":false})));
    let cancel = CancellationToken::new();
    let host = BotHost::start_with_scenario(
        &ctx,
        None,
        HostMode::Ephemeral,
        cancel.clone(),
        Some(runner.clone()),
        Some(scenario),
    )
    .await
    .unwrap();
    let inbox = inbox(&ctx);
    let send = |text: String| {
        InboxCommand::Send(SendInstruction {
            text,
            topic: None,
            workflow_hint: None,
            after: Vec::new(),
            placement: Placement::Local,
            detach: false,
            cwd: None,
        })
    };
    let id = inbox
        .submit("send", &send("Inspect project".into()))
        .unwrap();
    let result = inbox
        .await_result(id, Duration::from_secs(10))
        .await
        .unwrap();
    assert!(
        matches!(&result, InboxStatus::Done { result_json } if result_json.get("drone_id").is_some()),
        "{result:?}"
    );
    let botdb =
        noko_bot::schema::open(&ctx.app_root.join("bot/bot.sqlite"), ctx.clock().as_ref()).unwrap();
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let count: i64 = botdb
                .connection()
                .query_row(
                    "SELECT count(*) FROM activity_events WHERE kind_json LIKE '%DroneReceipt%'",
                    [],
                    |row| row.get(0),
                )
                .unwrap();
            if count > 0 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .unwrap();
    let id = inbox.submit("rotate", &send("x".repeat(700))).unwrap();
    assert!(matches!(
        inbox
            .await_result(id, Duration::from_secs(10))
            .await
            .unwrap(),
        InboxStatus::Done { .. }
    ));
    let receipts: String = botdb.connection().query_row("SELECT active_receipts_json FROM bot_session_epochs WHERE epoch > 0 ORDER BY epoch DESC LIMIT 1", [], |row| row.get(0)).unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&receipts)
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        1
    );
    // Stop the host after observing both lifecycle effects.
    drop(botdb);
    cancel.cancel();
    host.join().await.unwrap();
    assert_eq!(runner.inputs.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn submission_during_ephemeral_shutdown_is_not_stranded() {
    let (_temp, ctx) = context();
    for _ in 0..4 {
        let host = BotHost::start(&ctx, None, HostMode::Ephemeral, CancellationToken::new())
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(495)).await;
        let (id, started) = submit_or_host(&ctx, command()).await.unwrap();
        let outcome = inbox(&ctx)
            .await_result(id, Duration::from_secs(10))
            .await
            .unwrap();
        assert!(matches!(outcome, InboxStatus::Failed { .. }));
        host.join().await.unwrap();
        if let Some(started) = started {
            started.join().await.unwrap();
        }
    }
}

#[tokio::test]
async fn crash_after_dispatch_replay_uses_existing_drone() {
    use noko_orchestrator::{
        inbox::{Placement, SendInstruction},
        launcher::testing::ScriptedTurnRunner,
    };
    use std::sync::Arc;
    let (_temp, ctx) = context();
    noko_fsafe::ensure_private_dir(&ctx.app_root.join("bot"), &Default::default()).unwrap();
    noko_orchestrator::persona::Persona::write_default(ctx.app_root.join("bot/persona.toml"))
        .unwrap();
    std::fs::write(
        ctx.app_root.join("bot/persona.toml"),
        "default_model = \"test-model\"\n",
    )
    .unwrap();
    let scenario = ctx.cwd.join("replay-scenario.json");
    std::fs::write(
        &scenario,
        r#"{"mode":"strict","nodes":{"agent":[{"output":{"answer":"done"}}]}}"#,
    )
    .unwrap();
    let runner = Arc::new(ScriptedTurnRunner::default());
    runner.results.lock().unwrap().push_back(Ok(serde_json::json!({"kind":"Task","archetype":"readonly-qa","workflow_hint":null,"generate":false,"followup_of":[],"needs_mutation":false})));
    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let host = BotHost::start_with_scenario(
        &ctx,
        None,
        HostMode::Persistent,
        cancel.clone(),
        Some(runner),
        Some(scenario),
    )
    .await
    .unwrap();
    let inbox = inbox(&ctx);
    let id = inbox
        .submit(
            "replay-dispatch",
            &InboxCommand::Send(SendInstruction {
                text: "Inspect".into(),
                topic: None,
                workflow_hint: None,
                after: Vec::new(),
                placement: Placement::Local,
                detach: false,
                cwd: None,
            }),
        )
        .unwrap();
    let result = inbox
        .await_result(id, Duration::from_secs(10))
        .await
        .unwrap();
    let InboxStatus::Done { result_json } = result else {
        panic!("dispatch failed: {result:?}")
    };
    let drone = result_json["drone_id"].clone();
    cancel.cancel();
    host.join().await.unwrap();
    // Simulate process loss after dispatch and before inbox completion persisted.
    let clock = ctx.clock();
    let db = db::open(
        &ctx.app_root.join("bot/orchestrator.sqlite"),
        clock.as_ref(),
    )
    .unwrap();
    db.connection()
        .execute(
            "UPDATE inbox SET status='claimed', host_id='lost-host', result_json=NULL WHERE id=?1",
            [i64::from(id)],
        )
        .unwrap();
    drop(db);
    let host = BotHost::start_with_turn_runner(
        &ctx,
        None,
        HostMode::Ephemeral,
        CancellationToken::new(),
        Some(Arc::new(ScriptedTurnRunner::default())),
    )
    .await
    .unwrap();
    let replay = inbox
        .await_result(id, Duration::from_secs(10))
        .await
        .unwrap();
    assert!(
        matches!(replay, InboxStatus::Done { result_json } if result_json["drone_id"] == drone)
    );
    host.join().await.unwrap();
    let db = db::open(
        &ctx.app_root.join("bot/orchestrator.sqlite"),
        clock.as_ref(),
    )
    .unwrap();
    let count: i64 = db
        .connection()
        .query_row("SELECT count(*) FROM drones", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 1);
}

#[tokio::test]
async fn research_turn_launches_read_only_drone() {
    use noko_orchestrator::launcher::testing::ScriptedTurnRunner;
    use std::sync::Arc;
    let (_temp, ctx) = context();
    let scenario = ctx.cwd.join("research-scenario.json");
    std::fs::write(
        &scenario,
        r#"{"mode":"strict","nodes":{"agent":[{"output":{"answer":"evidence"}}]}}"#,
    )
    .unwrap();
    let runner = Arc::new(ScriptedTurnRunner::default());
    runner.results.lock().unwrap().push_back(Ok(serde_json::json!({"answer_markdown":"", "cited_doc_keys":[], "needs_research_drone":true, "research_plan":"find evidence"})));
    runner.results.lock().unwrap().push_back(Ok(serde_json::json!({"answer_markdown":"done", "cited_doc_keys":[], "needs_research_drone":false, "research_plan":""})));
    let host = BotHost::start_with_scenario(
        &ctx,
        None,
        HostMode::Ephemeral,
        CancellationToken::new(),
        Some(runner),
        Some(scenario),
    )
    .await
    .unwrap();
    let inbox = inbox(&ctx);
    let id = inbox
        .submit(
            "research-with-drone",
            &InboxCommand::Research {
                question: "Find evidence".into(),
                topic: None,
                thread: None,
            },
        )
        .unwrap();
    let result = inbox
        .await_result(id, Duration::from_secs(20))
        .await
        .unwrap();
    assert!(
        matches!(&result, InboxStatus::Done { result_json } if result_json["drone_refs"].as_array().is_some_and(|refs| refs.len() == 1)),
        "{result:?}"
    );
    host.join().await.unwrap();
    let clock = ctx.clock();
    let db = db::open(
        &ctx.app_root.join("bot/orchestrator.sqlite"),
        clock.as_ref(),
    )
    .unwrap();
    let records: i64 = db
        .connection()
        .query_row("SELECT count(*) FROM drones", [], |row| row.get(0))
        .unwrap();
    assert_eq!(records, 1);
}
