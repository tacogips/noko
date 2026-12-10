struct FixedAck(noko_mesh::rpc::DelegateAck);
impl noko_mesh::delegate_main::MainSession for FixedAck {
    fn delegate<'a>(
        &'a self,
        _: &'a str,
        _: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        _: &'a noko_mesh::delegate_main::WorkspaceArtifacts,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::DelegateAck>> {
        Box::pin(async move { Ok(self.0.clone()) })
    }
}

fn placement_request() -> noko_orchestrator::launcher::PlacementRequest {
    use noko_tasks::{TopicConfig, TopicId, TopicKind, TopicSandboxCeiling};
    noko_orchestrator::launcher::PlacementRequest {
        drone_id: uuid::Uuid::now_v7().try_into().unwrap(),
        topic: TopicConfig {
            id: TopicId::new("topic:test").unwrap(),
            kind: TopicKind::General,
            memory_id: "topic-test".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        },
        required_tags: vec![],
        required_capabilities: vec![],
        required_vendors: vec![],
        local_vendors: vec![],
        local_capabilities: vec![],
        lightweight: false,
        pin: None,
        force_local: false,
        exclude: vec![],
    }
}
fn placement_node(id: &str) -> noko_mesh::scheduler::PlacementNode {
    use noko_mesh::{
        heartbeat::PeerHealth,
        rpc::{NodeRole, NodeTelemetry},
        scheduler::PlacementNode,
        telemetry::CachedTelemetry,
    };
    PlacementNode {
        env_id: id.into(),
        health: PeerHealth::Online { missed: 0 },
        telemetry: CachedTelemetry {
            received_at_ms: 1000,
            snapshot: NodeTelemetry {
                node_id: id.into(),
                role: NodeRole::Sub,
                cpu_utilization: 0.2,
                memory_free_mib: 1024,
                disk_free_mib: 1024,
                active_drones: 0,
                max_drones: 1,
                delegatable_tags: vec![],
                capability_tags: vec![],
                toolchains: vec![],
                ai_quotas: vec![],
                workflow_catalog_digest: String::new(),
                active_tasks: vec![],
                epoch: 1,
            },
        },
        allow_tags: vec![],
        catalog_cache_hit: false,
    }
}

async fn verify_spillover(reason: noko_mesh::rpc::RejectReason) {
    let dir = tempfile::tempdir().unwrap();
    let scheduler = std::sync::Arc::new(
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap(),
    );
    scheduler.set_nodes(vec![placement_node("a"), placement_node("b")]);
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        scheduler,
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    main.set_session(
        "a".into(),
        std::sync::Arc::new(FixedAck(noko_mesh::rpc::DelegateAck::Rejected(reason))),
    )
    .unwrap();
    main.set_session(
        "b".into(),
        std::sync::Arc::new(FixedAck(noko_mesh::rpc::DelegateAck::Accepted)),
    )
    .unwrap();
    let plan = plan();
    let (node, dispatched) = main
        .place_and_delegate(&placement_request(), &plan, 1000)
        .await
        .unwrap();
    assert_eq!(node, "b");
    assert_eq!(u64::from(dispatched.attempt), 2);
    assert_eq!(
        store(&dir)
            .get(&format!("main/{}", plan.drone_id))
            .unwrap()
            .phase,
        MainFencePhase::Active("b".into(), 2)
    );
}

#[tokio::test]
async fn spillover_only_after_confirmed_reject() {
    verify_spillover(noko_mesh::rpc::RejectReason::Overloaded).await;
}

#[tokio::test]
async fn quota_exhausted_rejection_spills_to_next() {
    verify_spillover(noko_mesh::rpc::RejectReason::QuotaExhausted).await;
}

#[tokio::test]
async fn placement_reservation_is_released_after_rejection() {
    use noko_orchestrator::launcher::{PlacementDecision, PlacementPort, RemoteDroneExecutor};
    let dir = tempfile::tempdir().unwrap();
    let scheduler = std::sync::Arc::new(
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap(),
    );
    let mut node = placement_node("a");
    node.telemetry.received_at_ms = i64::try_from(
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis(),
    ).unwrap();
    scheduler.set_nodes(vec![node]);
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(), store(&dir), scheduler,
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    main.set_session("a".into(), std::sync::Arc::new(FixedAck(
        noko_mesh::rpc::DelegateAck::Rejected(noko_mesh::rpc::RejectReason::Overloaded),
    ))).unwrap();
    let mut request = placement_request();
    let plan = plan();
    request.drone_id = plan.drone_id;
    assert!(matches!(main.place(&request), PlacementDecision::Remote(_)));
    // Replacing the same reservation must not count against its own capacity.
    assert!(matches!(main.place(&request), PlacementDecision::Remote(_)));
    assert!(!main.delegate(&plan, "a").await.unwrap().accepted);
    assert!(matches!(main.place(&placement_request()), PlacementDecision::Remote(_)));
}
