#![forbid(unsafe_code)]

use std::time::Duration;

use noko::composition::{
    Composition,
    bots::{BotHost, HostMode},
    mesh::remote_executor,
};
use tokio_util::sync::CancellationToken;

fn context() -> (tempfile::TempDir, Composition) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let ctx = Composition::from_parts(
        Default::default(),
        [
            ("PATH".into(), "/usr/bin:/bin".into()),
            ("HOME".into(), root.to_string_lossy().into_owned()),
        ]
        .into_iter()
        .collect(),
        root.clone(),
        root.clone(),
        root.join("app"),
        root.join("noko"),
    );
    (temp, ctx)
}

fn seed(ctx: &Composition, role: &str, peer: bool) {
    use noko_mesh::{handshake::HandshakeStore, rpc::NodeRole};
    noko_fsafe::ensure_private_dir(&ctx.app_root.join("bot"), &Default::default()).unwrap();
    noko_orchestrator::persona::Persona::write_default(ctx.app_root.join("bot/persona.toml"))
        .unwrap();
    HandshakeStore::open(&ctx.app_root, NodeRole::Main, "main").unwrap();
    let db =
        noko_mesh::db::open(&ctx.app_root.join("mesh/mesh.sqlite"), ctx.clock().as_ref()).unwrap();
    let c = db.connection();
    c.execute_batch("CREATE TABLE mesh_config (singleton INTEGER PRIMARY KEY, env_id TEXT NOT NULL, role TEXT NOT NULL, listen TEXT, tailscale_socket TEXT NOT NULL); CREATE TABLE mesh_peer_addrs (env_id TEXT PRIMARY KEY, addr TEXT);").unwrap();
    c.execute(
        "INSERT INTO mesh_config VALUES(1,'main',?1,NULL,'/tmp/no-tailscale.sock')",
        [role],
    )
    .unwrap();
    if peer {
        c.execute(
            "INSERT INTO peers(env_id,peer_id,role) VALUES('sub','peer-test','sub')",
            [],
        )
        .unwrap();
        c.execute(
            "INSERT INTO mesh_peer_addrs VALUES('sub','100.64.0.2:47300')",
            [],
        )
        .unwrap();
    }
}

#[tokio::test]
async fn enrolled_main_alone_enables_remote_executor() {
    let (_temp, ctx) = context();
    assert!(remote_executor(&ctx).unwrap().is_none());
    seed(&ctx, "sub", true);
    assert!(remote_executor(&ctx).unwrap().is_none());
    let db =
        noko_mesh::db::open(&ctx.app_root.join("mesh/mesh.sqlite"), ctx.clock().as_ref()).unwrap();
    db.connection()
        .execute("UPDATE mesh_config SET role='main'", [])
        .unwrap();
    db.connection()
        .execute("DELETE FROM mesh_peer_addrs", [])
        .unwrap();
    assert!(remote_executor(&ctx).unwrap().is_none());
    db.connection()
        .execute(
            "INSERT INTO mesh_peer_addrs VALUES('sub','100.64.0.2:47300')",
            [],
        )
        .unwrap();
    assert!(remote_executor(&ctx).unwrap().is_some());
}

#[tokio::test]
async fn host_recovers_remote_drone_through_enrolled_delegator() {
    use noko_orchestrator::{
        caps::{
            Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin,
            WorkspaceSnapshot,
        },
        state::{DroneRecord, DroneState, DroneStore, Placement},
    };
    let (_temp, ctx) = context();
    seed(&ctx, "main", true);
    let clock = ctx.clock();
    let plan = ResolvedLaunchPlan {
        drone_id: "018f0000-0000-7000-8000-000000000001".parse().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        origin: WorkflowOrigin::Registered,
        payloads: Default::default(),
        definition: serde_json::json!({}),
        definition_sha256: "0".repeat(64),
        params: serde_json::json!({}),
        caps: WorkflowCaps::default(),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: Default::default(),
        workspace: WorkspaceSnapshot::None,
        executor: Executor::Remote("sub".into()),
        previous_outputs: vec![],
        digest: LaunchDigest("0".repeat(64)),
    };
    let mut store = DroneStore::new(
        noko_orchestrator::db::open(
            &ctx.app_root.join("bot/orchestrator.sqlite"),
            clock.as_ref(),
        )
        .unwrap(),
        clock.clone(),
        ctx.redactor(),
    );
    let record = DroneRecord {
        id: plan.drone_id,
        topic: plan.topic.clone(),
        attempt: plan.attempt,
        state: DroneState::Queued,
        placement: Placement::Remote {
            env_id: "sub".into(),
        },
        origin: plan.origin,
        launch_digest: plan.digest.clone(),
        output_ref: None,
        followups: vec![],
        worktree: None,
        created_at: "now".into(),
        updated_at: "now".into(),
    };
    store
        .create_with_plan(&record, &plan, clock.now().timestamp_millis() + 1000)
        .unwrap();
    let cancel = CancellationToken::new();
    let host = BotHost::start(&ctx, None, HostMode::Persistent, cancel.clone())
        .await
        .unwrap();
    let mesh_db =
        noko_mesh::db::open(&ctx.app_root.join("mesh/mesh.sqlite"), clock.as_ref()).unwrap();
    let fences = noko_mesh::delegate_main::MainFenceStore::new(mesh_db).unwrap();
    let task = format!("main/{}", plan.drone_id);
    assert!(
        matches!(fences.get(&task).unwrap().phase, noko_mesh::delegate_main::MainFencePhase::PendingAck(ref node, 1) if node == "sub")
    );
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if store.get(plan.drone_id).unwrap().unwrap().state == DroneState::FailedError {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .unwrap();
    let db = noko_orchestrator::db::open(
        &ctx.app_root.join("bot/orchestrator.sqlite"),
        clock.as_ref(),
    )
    .unwrap();
    let reason: String = db
        .connection()
        .query_row(
            "SELECT failure_reason FROM drone_events WHERE drone=?1 AND failure_reason IS NOT NULL",
            [plan.drone_id.to_string()],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(reason, "NodeLost");
    cancel.cancel();
    host.join().await.unwrap();
}

#[cfg(unix)]
async fn usage_probe(
    vendor: noko_ai_agents::core::Vendor,
    executable: &str,
    output: &str,
) -> noko_mesh::rpc::AiQuotaHeadroom {
    use noko_mesh::telemetry::QuotaProbe;
    use std::{os::unix::fs::PermissionsExt, sync::Arc};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(executable);
    std::fs::write(&path, format!("#!/bin/sh\nprintf '%s\\n' '{}'\n", output)).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let probe = noko::composition::mesh::SubscriptionQuotaProbe {
        vendors: vec![vendor],
        env: [("PATH".into(), dir.path().display().to_string())].into(),
        clock: Arc::new(noko_clock::SystemClock),
    };
    let mut results = probe.quotas().await;
    assert_eq!(results.len(), 1);
    results.remove(0)
}

#[cfg(unix)]
#[tokio::test]
async fn kiro_zero_capacity_without_percentage_is_limited() {
    let result = usage_probe(
        noko_ai_agents::core::Vendor::KiroAcp,
        "kiro-cli",
        "Trial credits: 0/0",
    )
    .await;
    assert_eq!(result.vendor, "kiro-acp");
    assert_eq!(result.remaining_ratio, 0.0);
    assert!(result.rate_limited);
}

#[cfg(unix)]
#[tokio::test]
async fn kiro_zero_capacity_with_percentage_is_limited() {
    let result = usage_probe(
        noko_ai_agents::core::Vendor::KiroAcp,
        "kiro-cli",
        "Credits (0 of 0 covered in plan), 0%",
    )
    .await;
    assert_eq!(result.vendor, "kiro-acp");
    assert_eq!(result.remaining_ratio, 0.0);
    assert!(result.rate_limited);
}

#[cfg(unix)]
#[tokio::test]
async fn muse_reports_measured_headroom() {
    let result = usage_probe(
        noko_ai_agents::core::Vendor::MuseAcp,
        "muse",
        r#"{"allowance":{"fiveHour":{"usedPercent":40},"weekly":{"usedPercent":75}}}"#,
    )
    .await;
    assert_eq!(result.vendor, "muse-acp");
    assert_eq!(result.remaining_ratio, 0.25);
    assert!(!result.rate_limited);
}
