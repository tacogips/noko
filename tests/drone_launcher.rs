#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;

#[cfg(target_os = "macos")]
#[path = "fixtures/drones/live.rs"]
mod live;

#[cfg(target_os = "macos")]
#[path = "fixtures/drones/seatbelt.rs"]
mod seatbelt;

#[path = "fixtures/drones/boundary.rs"]
mod boundary;

use noko::composition::drones::CompositionWorkflowCatalog;
use noko_orchestrator::launcher::WorkflowCatalogPort;
use std::fs;

#[test]
fn catalog_port_lists_registered_workflows() {
    let env = config_db::IsolatedNokoEnv::new();
    let base = env.root();
    let project = base.join("project");
    let workflow = base.join("simple");
    fs::create_dir_all(&workflow).unwrap();
    fs::copy(
        concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/drones/complete/workflow.json"
        ),
        workflow.join("workflow.json"),
    )
    .unwrap();
    let direct = base.join("direct");
    fs::create_dir_all(&direct).unwrap();
    let mut direct_definition: serde_json::Value =
        serde_json::from_slice(&fs::read(workflow.join("workflow.json")).unwrap()).unwrap();
    direct_definition["id"] = "authored-id".into();
    direct_definition["description"] = "A directly selected workflow".into();
    direct_definition["tags"] = serde_json::json!(["review", "readonly"]);
    fs::write(
        direct.join("workflow.json"),
        serde_json::to_vec(&direct_definition).unwrap(),
    )
    .unwrap();
    env.register_workflow_path(&workflow);
    env.register_workflow_path(&direct);
    fs::create_dir_all(&project).unwrap();
    let composition = noko::composition::Composition::from_parts(
        Default::default(),
        [(
            "XDG_CONFIG_HOME".to_owned(),
            env.xdg_dir().to_string_lossy().into_owned(),
        )]
        .into(),
        env.home_dir().to_path_buf(),
        project,
        base.join("app"),
        base.join("noko"),
    );
    let catalog = CompositionWorkflowCatalog::from_composition(&composition);
    let entries = catalog.list();
    let entry = entries
        .iter()
        .find(|entry| entry.workflow_id == "simple")
        .expect("registered workflow should be listed");
    let (definition, digest) = catalog
        .load("simple")
        .expect("registered workflow should load");
    assert_eq!(definition["id"], "simple");
    assert!(!digest.is_empty());
    assert_eq!(entry.content_sha256, digest);
    let direct_entry = entries
        .iter()
        .find(|entry| entry.workflow_id == "authored-id")
        .expect("direct workflow should be listed");
    assert_eq!(direct_entry.description, "A directly selected workflow");
    assert_eq!(direct_entry.tags, ["review", "readonly"]);
    assert_eq!(catalog.load("authored-id").unwrap().0["id"], "authored-id");
    assert!(catalog.load("missing").is_none());
}

fn launch_fixture(
    scenario: &str,
) -> (
    tempfile::TempDir,
    noko::composition::drones::LocalDroneLauncher,
    noko_orchestrator::caps::ResolvedLaunchPlan,
) {
    use noko_orchestrator::caps::{
        Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin, WorkspaceSnapshot,
    };
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let app_root = root.join("app");
    fs::create_dir_all(&app_root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&app_root, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let composition = noko::composition::Composition::from_parts(
        Default::default(),
        Default::default(),
        root.clone(),
        root.clone(),
        app_root.clone(),
        root.join("noko"),
    );
    let fixture = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/drones")
        .join(scenario);
    let definition =
        serde_json::from_slice(&fs::read(fixture.join("workflow.json")).unwrap()).unwrap();
    let plan = ResolvedLaunchPlan {
        drone_id: "018f0000-0000-7000-8000-000000000001".parse().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        origin: WorkflowOrigin::Registered,
        definition,
        definition_sha256: "0".repeat(64),
        payloads: Default::default(),
        params: serde_json::json!({}),
        caps: WorkflowCaps::default(),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: Default::default(),
        workspace: WorkspaceSnapshot::None,
        executor: Executor::Local,
        previous_outputs: vec![],
        digest: LaunchDigest("0".repeat(64)),
    };
    let launcher = noko::composition::drones::LocalDroneLauncher::new(
        composition,
        root,
        Some(fixture.join("scenario.json")),
        None,
    );
    (temp, launcher, plan)
}

#[tokio::test]
async fn launcher_completes_mock_workflow_and_returns_output() {
    use noko_orchestrator::{
        launcher::{DroneEventSink, DroneLauncher, DroneSignal},
        receipt::DroneTerminalStatus,
        state::DroneEvent,
    };
    let (_temp, launcher, plan) = launch_fixture("complete");
    let (sink, mut events) = DroneEventSink::channel();
    let outcome = launcher
        .launch(&plan, sink, tokio_util::sync::CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(outcome.terminal, DroneTerminalStatus::Completed);
    let output: serde_json::Value =
        serde_json::from_slice(&fs::read(outcome.output.path).unwrap()).unwrap();
    assert_eq!(output, serde_json::json!({"value": 2}));
    let mut first_progress = false;
    let mut completed = false;
    while let Ok(signal) = events.try_recv() {
        match signal {
            DroneSignal::Event(DroneEvent::FirstProgress) => first_progress = true,
            DroneSignal::Event(DroneEvent::CompleteOk) => completed = true,
            _ => {}
        }
    }
    assert!(first_progress && completed);
}

#[tokio::test]
async fn launcher_keeps_attempts_isolated() {
    use noko_orchestrator::{
        launcher::{DroneEventSink, DroneLauncher},
        receipt::DroneTerminalStatus,
    };
    let (_temp, launcher, mut plan) = launch_fixture("complete");
    let mut paths = Vec::new();
    for attempt in 1..=2_u64 {
        plan.attempt = attempt.try_into().unwrap();
        let (sink, _events) = DroneEventSink::channel();
        let outcome = launcher
            .launch(&plan, sink, tokio_util::sync::CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(outcome.terminal, DroneTerminalStatus::Completed);
        assert!(outcome.output.path.is_file());
        paths.push(outcome.output.path);
    }
    assert_ne!(paths[0], paths[1]);
    assert!(paths[0].is_file() && paths[1].is_file());
}

#[tokio::test]
async fn launcher_cancel_confirms_teardown() {
    use noko_orchestrator::{
        launcher::{DroneEventSink, DroneLauncher, DroneSignal},
        receipt::DroneTerminalStatus,
        state::DroneEvent,
    };
    let (_temp, launcher, plan) = launch_fixture("stall");
    let (sink, mut events) = DroneEventSink::channel();
    let cancellation = tokio_util::sync::CancellationToken::new();
    let run = launcher.launch(&plan, sink, cancellation.clone());
    tokio::pin!(run);
    loop {
        tokio::select! {
            result = &mut run => panic!("workflow ended before cancellation: {result:?}"),
            signal = events.recv() => match signal.expect("event channel closed") {
                DroneSignal::Event(DroneEvent::FirstProgress) => break,
                DroneSignal::Event(DroneEvent::CancelTeardownConfirmed) => panic!("teardown confirmed before cancellation"),
                _ => {}
            },
            _ = tokio::time::sleep(std::time::Duration::from_secs(10)) => panic!("workflow did not start"),
        }
    }
    cancellation.cancel();
    let result = tokio::time::timeout(std::time::Duration::from_secs(10), &mut run)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(result.terminal, DroneTerminalStatus::Cancelled);
    assert!(
        std::iter::from_fn(|| events.try_recv().ok()).any(|event| matches!(
            event,
            DroneSignal::Event(DroneEvent::CancelTeardownConfirmed)
        ))
    );
}

#[cfg(unix)]
#[tokio::test]
async fn launcher_previous_outputs_mounted_readonly() {
    use noko_orchestrator::{
        db,
        launcher::{DroneEventSink, DroneLauncher},
        output_ref::OutputStore,
        receipt::{DroneCompletionReceipt, DroneTerminalStatus},
    };
    use std::os::unix::fs::PermissionsExt;
    let (temp, _, mut plan) = launch_fixture("complete");
    let root = temp.path().canonicalize().unwrap();
    let app = root.join("app");
    let db = db::open(&app.join("orchestrator.sqlite"), &noko_clock::SystemClock).unwrap();
    let mut outputs = OutputStore::open(&app, db).unwrap();
    let prior = "018f0000-0000-7000-8000-000000000002".parse().unwrap();
    let receipt = DroneCompletionReceipt {
        drone_id: prior,
        topic: plan.topic.clone(),
        status: DroneTerminalStatus::Completed,
        exit_code: Some(0),
        steps_completed: 1,
        artifact_count: 0,
        output_ref: "018f0000-0000-7000-8000-000000000003".parse().unwrap(),
    };
    let output_ref = outputs
        .commit_default(
            prior,
            1_u64.try_into().unwrap(),
            &plan.topic,
            "text/plain",
            &b"previous result"[..],
            receipt,
        )
        .unwrap();
    plan.previous_outputs.push(output_ref);
    let ctx = noko::composition::Composition::from_parts(
        Default::default(),
        Default::default(),
        root.clone(),
        root.clone(),
        app.clone(),
        root.join("noko"),
    );
    let scenario = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/drones/complete/scenario.json");
    let launcher = noko::composition::drones::LocalDroneLauncher::new(
        ctx,
        root,
        Some(scenario),
        Some(outputs),
    );
    let (sink, _events) = DroneEventSink::channel();
    launcher
        .launch(&plan, sink, tokio_util::sync::CancellationToken::new())
        .await
        .unwrap();
    let path = app
        .join("drones")
        .join(plan.drone_id.to_string())
        .join("attempts")
        .join(plan.attempt.to_string())
        .join("inputs/previous")
        .join(format!("{prior}.txt"));
    assert_eq!(fs::read(&path).unwrap(), b"previous result");
    assert_eq!(
        fs::metadata(path).unwrap().permissions().mode() & 0o777,
        0o400
    );
}

fn turn_fixture(
    scenario: &str,
) -> (
    tempfile::TempDir,
    noko::composition::drones::CompositionTurnRunner,
) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let app = root.join("app");
    fs::create_dir_all(&app).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&app, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let ctx = noko::composition::Composition::from_parts(
        Default::default(),
        Default::default(),
        root.clone(),
        root.clone(),
        app,
        root.join("noko"),
    );
    let scenario = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/drones/turn")
        .join(scenario);
    let runner = noko::composition::drones::CompositionTurnRunner::new(
        ctx,
        root,
        Some(scenario),
        noko_workflow::instance::Backend::CodexAgent,
        "test-model".into(),
    );
    (temp, runner)
}

fn route_turn() -> noko_orchestrator::launcher::StructuredTurn {
    noko_orchestrator::launcher::StructuredTurn {
        kind: noko_orchestrator::launcher::TurnKind::Route,
        topic: "topic:test".parse().unwrap(),
        input: serde_json::json!({"prompt":"route this"}),
        timeout: std::time::Duration::from_secs(10),
    }
}

#[tokio::test]
async fn turn_runner_parses_route_output() {
    use noko_orchestrator::launcher::TurnRunner;
    let (_temp, runner) = turn_fixture("route.json");
    let output = runner.run_structured(route_turn()).await.unwrap();
    assert_eq!(output["kind"], "Question");
    assert_eq!(output["generate"], false);
}

#[tokio::test]
async fn turn_runner_rejects_invalid_json() {
    use noko_orchestrator::launcher::{TurnKind, TurnRunner};
    assert!(
        noko::composition::drones::parse_turn_output(
            TurnKind::Route,
            serde_json::Value::String("{".into())
        )
        .is_err()
    );
    let (_temp, runner) = turn_fixture("invalid.json");
    let error = runner.run_structured(route_turn()).await.unwrap_err();
    assert!(error.to_string().contains("unknown variant"), "{error}");
}

#[tokio::test]
async fn launcher_reports_runner_rejection_as_failure_event() {
    use noko_orchestrator::{
        launcher::{DroneEventSink, DroneLauncher, DroneSignal},
        state::DroneEvent,
    };
    let (_temp, launcher, mut plan) = launch_fixture("complete");
    plan.payloads.insert(
        noko_workflow::model::NodeId::new("missing-node").unwrap(),
        serde_json::json!({"model": "test-model"}),
    );
    let (sink, mut events) = DroneEventSink::channel();
    let result = launcher
        .launch(&plan, sink, tokio_util::sync::CancellationToken::new())
        .await;
    assert!(result.is_err());
    assert!(
        std::iter::from_fn(|| events.try_recv().ok())
            .any(|event| matches!(event, DroneSignal::Event(DroneEvent::FailError)))
    );
}

#[tokio::test]
async fn launcher_persists_bound_model_and_shell_policy() {
    use noko_orchestrator::{
        archetypes::{ArchetypeKind, Archetypes},
        launcher::{DroneEventSink, DroneLauncher},
        receipt::DroneTerminalStatus,
    };
    let (temp, _, mut plan) = launch_fixture("complete");
    let root = temp.path().canonicalize().unwrap();
    let bound = Archetypes::load()
        .unwrap()
        .bind(
            ArchetypeKind::ShellCheck,
            noko_workflow::instance::Backend::CodexAgent,
            "bound-model",
        )
        .unwrap();
    plan.definition = bound.definition;
    plan.payloads = bound.payloads;
    let scenario = root.join("shell-scenario.json");
    fs::write(
        &scenario,
        serde_json::to_vec(&serde_json::json!({
            "mode": "strict", "nodes": {"agent": [{"output": {"ok": true}}]}
        }))
        .unwrap(),
    )
    .unwrap();
    let ctx = noko::composition::Composition::from_parts(
        Default::default(),
        Default::default(),
        root.clone(),
        root.clone(),
        root.join("app"),
        root.join("noko"),
    );
    let launcher =
        noko::composition::drones::LocalDroneLauncher::new(ctx, root.clone(), Some(scenario), None);
    let (sink, _events) = DroneEventSink::channel();
    let outcome = launcher
        .launch(&plan, sink, tokio_util::sync::CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(outcome.terminal, DroneTerminalStatus::Completed);
    let attempt = root
        .join("app/drones")
        .join(plan.drone_id.to_string())
        .join("attempts")
        .join(plan.attempt.to_string());
    let agent: serde_json::Value =
        serde_json::from_slice(&fs::read(attempt.join("workflow/bound-agent-0.json")).unwrap())
            .unwrap();
    assert_eq!(agent["agentToolPolicy"]["preset"], "shell-readonly");
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&attempt.join("sessions")).unwrap(),
    );
    let admission: Vec<u8> = db
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row(
                    "SELECT admission_json FROM workflow_execution_admissions",
                    [],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    let admission: serde_json::Value = serde_json::from_slice(&admission).unwrap();
    assert_eq!(
        admission["launchOverrides"]["nodePatch"]["agent"]["executionBackend"],
        "codex-agent"
    );
    assert_eq!(
        admission["launchOverrides"]["nodePatch"]["agent"]["model"],
        "bound-model"
    );
    boundary::verify(
        agent,
        &admission["launchOverrides"]["nodePatch"]["agent"],
        root,
    )
    .await;
}
