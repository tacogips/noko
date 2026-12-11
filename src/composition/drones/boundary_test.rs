use super::*;
use noko_ai_agents::{
    core::{AgentError, SessionConfig, ToolPolicyPreset, TurnResult, Vendor},
    executor::{
        BoxFuture as AgentFuture, ClientHandle, Executor, ScriptedExecutor, ScriptedSession,
        Session,
    },
};
use noko_orchestrator::{
    archetypes::{ArchetypeKind, Archetypes},
    caps::{
        Executor as PlanExecutor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin,
        WorkspaceSnapshot,
    },
    launcher::{DroneEventSink, DroneLauncher},
    receipt::DroneTerminalStatus,
};
use std::sync::Arc;

struct Capture {
    inner: ScriptedExecutor,
    configs: Mutex<Vec<SessionConfig>>,
}

impl Executor for Capture {
    fn open_session(
        &self,
        config: SessionConfig,
        client: Arc<dyn ClientHandle>,
    ) -> AgentFuture<'_, Result<Box<dyn Session>, AgentError>> {
        self.configs.lock().unwrap().push(config.clone());
        self.inner.open_session(config, client)
    }
}

#[tokio::test]
async fn launcher_passes_bound_session_config_to_adapter() {
    use std::os::unix::fs::PermissionsExt;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let checkout = root.join("checkout");
    let app = root.join("app");
    let bin = root.join("bin");
    std::fs::create_dir(&bin).unwrap();
    std::os::unix::fs::symlink("/usr/bin/git", bin.join("git")).unwrap();
    std::fs::create_dir(&checkout).unwrap();
    std::fs::create_dir(&app).unwrap();
    std::fs::set_permissions(&app, std::fs::Permissions::from_mode(0o700)).unwrap();
    assert!(
        std::process::Command::new("/usr/bin/git")
            .env_clear()
            .arg("-C")
            .arg(&checkout)
            .args(["init", "-q"])
            .status()
            .unwrap()
            .success()
    );
    let bound = Archetypes::load()
        .unwrap()
        .bind(
            ArchetypeKind::ShellCheck,
            noko_workflow::instance::Backend::CodexAgent,
            "bound-model",
        )
        .unwrap();
    let plan = ResolvedLaunchPlan {
        drone_id: "018f0000-0000-7000-8000-000000000001".parse().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        origin: WorkflowOrigin::Archetype,
        definition: bound.definition,
        definition_sha256: "0".repeat(64),
        payloads: bound.payloads,
        params: serde_json::json!({"prompt":"inspect workspace"}),
        caps: WorkflowCaps::default(),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: Default::default(),
        workspace: WorkspaceSnapshot::None,
        executor: PlanExecutor::Local,
        previous_outputs: vec![],
        digest: LaunchDigest("0".repeat(64)),
    };
    let (policy, _) = sandbox_policy(
        &plan.effective_policy,
        &checkout,
        &checkout.join(".git"),
        &checkout,
        false,
    )
    .unwrap();
    assert_eq!(super::super::tool_grant::for_plan(&plan, &policy).len(), 1);
    let mut writable = policy.clone();
    writable.write_paths.push(checkout.clone());
    assert!(super::super::tool_grant::for_plan(&plan, &writable).is_empty());
    let mut untrusted = plan.clone();
    untrusted.origin = WorkflowOrigin::Registered;
    assert!(super::super::tool_grant::for_plan(&untrusted, &policy).is_empty());
    let capture = Arc::new(Capture {
        inner: ScriptedExecutor::new(vec![ScriptedSession::new(
            vec![],
            TurnResult {
                result_text: "done".into(),
                vendor_session_id: None,
                usage: None,
                stop_reason: "end_turn".into(),
            },
        )]),
        configs: Mutex::new(Vec::new()),
    });
    let ctx = crate::composition::Composition {
        parity_overrides: Default::default(),
        env: [("PATH".into(), bin.to_string_lossy().into_owned())]
            .into_iter()
            .collect(),
        home: root.clone(),
        cwd: checkout.clone(),
        app_root: app,
        executable: root.join("noko"),
    };
    let mut launcher = LocalDroneLauncher::new(ctx, checkout, None, None);
    launcher.agent_test_executor = Some(capture.clone());
    let (sink, _events) = DroneEventSink::channel();
    let result = launcher
        .launch(&plan, sink, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.terminal, DroneTerminalStatus::Completed);
    let configs = capture.configs.lock().unwrap();
    assert_eq!(configs.len(), 1);
    assert_eq!(configs[0].vendor, Vendor::Codex);
    assert_eq!(configs[0].model.as_deref(), Some("bound-model"));
    assert_eq!(
        configs[0].tool_policy_preset,
        Some(ToolPolicyPreset::ShellReadonly)
    );
}
