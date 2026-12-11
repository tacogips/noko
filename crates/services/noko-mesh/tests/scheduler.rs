use noko_mesh::{
    heartbeat::PeerHealth,
    rpc::{ActiveTask, AiQuotaHeadroom, NodeRole, NodeTelemetry},
    scheduler::{MeshScheduler, PlacementNode},
    telemetry::CachedTelemetry,
};
use noko_orchestrator::launcher::{PlacementDecision, PlacementRequest};
use noko_tasks::{TopicConfig, TopicId, TopicKind, TopicSandboxCeiling, WorkspaceSyncMode};
use rusqlite::Connection;

fn request() -> PlacementRequest {
    PlacementRequest {
        drone_id: uuid::Uuid::now_v7().try_into().unwrap(),
        topic: TopicConfig {
            id: TopicId::new("topic:demo").unwrap(),
            kind: TopicKind::General,
            memory_id: "topic-demo".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        },
        required_tags: vec![],
        required_capabilities: vec!["auth:git".into()],
        required_vendors: vec![],
        local_vendors: vec![],
        local_capabilities: vec![],
        lightweight: false,
        pin: None,
        force_local: false,
        exclude: vec![],
    }
}
fn node(id: &str) -> PlacementNode {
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
                delegatable_tags: vec!["rust".into()],
                capability_tags: vec!["auth:git".into(), "checkout:demo".into()],
                toolchains: vec![],
                ai_quotas: vec![],
                workflow_catalog_digest: String::new(),
                active_tasks: vec![],
                epoch: 1,
            },
        },
        allow_tags: vec!["rust".into()],
        catalog_cache_hit: false,
    }
}
fn scheduler(nodes: Vec<PlacementNode>) -> MeshScheduler {
    let s = MeshScheduler::new(Connection::open_in_memory().unwrap()).unwrap();
    s.set_nodes(nodes);
    s
}
fn remote(id: &str) -> PlacementDecision {
    PlacementDecision::Remote(id.into())
}
fn none(d: PlacementDecision) {
    assert!(matches!(d, PlacementDecision::NoEligibleNode(_)), "{d:?}");
}
#[test]
fn hard_filter_excludes_offline_and_stale() {
    let mut a = node("a");
    a.health = PeerHealth::Offline;
    let mut b = node("b");
    b.telemetry.received_at_ms = 0;
    none(scheduler(vec![a, b]).select_at(&request(), 45_001));
    assert_eq!(
        scheduler(vec![node("a")]).select_at(&request(), 1000),
        remote("a")
    );
}
#[test]
fn local_only_topic_never_remote() {
    let mut r = request();
    r.topic.allow_delegate_nodes = Some(vec![]);
    r.local_capabilities.push("auth:git".into());
    assert_eq!(
        scheduler(vec![node("a")]).select_at(&r, 1000),
        PlacementDecision::Local
    );
    r.pin = Some("a".into());
    none(scheduler(vec![node("a")]).select_at(&r, 1000));
}
#[test]
fn pinned_ineligible_node_fails_closed() {
    let mut r = request();
    r.pin = Some("a".into());
    let mut a = node("a");
    a.health = PeerHealth::Offline;
    none(scheduler(vec![a, node("b")]).select_at(&r, 1000));
}
#[test]
fn required_tags_and_auth_caps_enforced() {
    let mut r = request();
    r.required_tags.push("rust".into());
    r.required_capabilities.push("auth:git".into());
    let s = scheduler(vec![node("a")]);
    assert_eq!(s.select_at(&r, 1000), remote("a"));
    r.required_capabilities.push("auth:missing".into());
    none(s.select_at(&r, 1000));
}
#[test]
fn delegate_policy_allow_tags_enforced() {
    let mut r = request();
    r.required_tags.push("rust".into());
    let mut n = node("a");
    n.allow_tags.clear();
    none(scheduler(vec![n.clone()]).select_at(&r, 1000));
    n.allow_tags.push("rust".into());
    assert_eq!(scheduler(vec![n]).select_at(&r, 1000), remote("a"));
}
#[test]
fn quota_exhausted_vendor_excluded() {
    let mut r = request();
    r.required_vendors.push("vendor".into());
    let mut n = node("a");
    n.telemetry.snapshot.ai_quotas.push(AiQuotaHeadroom {
        vendor: "vendor".into(),
        remaining_ratio: 0.0,
        rate_limited: false,
        resets_at: None,
    });
    none(scheduler(vec![n.clone()]).select_at(&r, 1000));
    n.telemetry.snapshot.ai_quotas[0].remaining_ratio = 0.8;
    n.telemetry.snapshot.ai_quotas[0].rate_limited = true;
    none(scheduler(vec![n.clone()]).select_at(&r, 1000));
    n.telemetry.snapshot.ai_quotas[0].rate_limited = false;
    assert_eq!(scheduler(vec![n.clone()]).select_at(&r, 1000), remote("a"));
    n.telemetry.snapshot.ai_quotas.clear();
    assert_eq!(scheduler(vec![n]).select_at(&r, 1000), remote("a"));
}
#[test]
fn reservations_prevent_burst_overcommit() {
    let s = scheduler(vec![node("a")]);
    assert_eq!(
        s.select_and_reserve_at(&request(), "drone", 1000).unwrap(),
        remote("a")
    );
    none(s.select_and_reserve_at(&request(), "other", 1000).unwrap());
    s.release("a", "drone").unwrap();
    assert_eq!(s.select_at(&request(), 1000), remote("a"));
}
#[test]
fn reservation_expires() {
    let mut n = node("a");
    n.telemetry.received_at_ms = 61_000;
    let s = scheduler(vec![n]);
    s.reserve("a", "drone", 1000).unwrap();
    none(s.select_at(&request(), 60_999));
    assert_eq!(s.select_at(&request(), 61_000), remote("a"));
}
#[test]
fn reconciliation_removes_observed_and_expired_reservations() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("reservations.sqlite");
    let s = MeshScheduler::new(Connection::open(&path).unwrap()).unwrap();
    s.reserve("a", "observed", 1_000).unwrap();
    s.reserve("a", "expired", 0).unwrap();
    s.reserve("a", "pending", 1_000).unwrap();
    s.reserve("b", "observed", 1_000).unwrap();
    let mut telemetry = node("a").telemetry.snapshot;
    telemetry.active_tasks.push(ActiveTask {
        task_id: "observed".into(),
        attempt_id: 1,
        state: "running".into(),
    });
    s.reconcile_with_telemetry("a", &telemetry, 60_000).unwrap();
    let connection = Connection::open(path).unwrap();
    let mut query = connection
        .prepare("SELECT env, drone FROM reservations ORDER BY env, drone")
        .unwrap();
    let remaining: Vec<(String, String)> = query
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .unwrap()
        .map(Result::unwrap)
        .collect();
    assert_eq!(
        remaining,
        [
            ("a".into(), "pending".into()),
            ("b".into(), "observed".into())
        ]
    );
}
#[test]
fn deterministic_ranking_ties() {
    let s = scheduler(vec![node("z"), node("a")]);
    assert_eq!(s.select_at(&request(), 1000), remote("a"));
}
#[test]
fn lower_load_and_higher_quota_rank_first() {
    let mut r = request();
    r.required_vendors.push("vendor".into());
    let mut a = node("a");
    let mut b = node("b");
    a.telemetry.snapshot.cpu_utilization = 0.8;
    b.telemetry.snapshot.cpu_utilization = 0.1;
    assert_eq!(
        scheduler(vec![a.clone(), b.clone()]).select_at(&r, 1000),
        remote("b")
    );
    a.telemetry.snapshot.cpu_utilization = 0.2;
    b.telemetry.snapshot.cpu_utilization = 0.2;
    for (n, ratio) in [(&mut a, 0.2), (&mut b, 0.9)] {
        n.telemetry.snapshot.ai_quotas.push(AiQuotaHeadroom {
            vendor: "vendor".into(),
            remaining_ratio: ratio,
            rate_limited: false,
            resets_at: None,
        });
    }
    assert_eq!(scheduler(vec![a, b]).select_at(&r, 1000), remote("b"));
}
#[test]
fn lightweight_defaults_local() {
    let mut r = request();
    r.lightweight = true;
    r.local_capabilities.push("auth:git".into());
    assert_eq!(
        scheduler(vec![]).select_at(&r, 1000),
        PlacementDecision::Local
    );
    r.required_vendors.push("vendor".into());
    r.local_vendors.push("vendor".into());
    assert_eq!(
        scheduler(vec![node("a")]).select_at(&r, 1000),
        PlacementDecision::Local
    );
}
#[test]
fn gitremoteref_topics_ineligible() {
    let mut r = request();
    r.topic.kind = TopicKind::GitRepo {
        root_path: "/tmp".into(),
        default_remote: None,
        sync_mode: WorkspaceSyncMode::GitRemoteRef,
    };
    none(scheduler(vec![node("a")]).select_at(&r, 1000));
}
#[test]
fn presynced_requires_checkout_tag() {
    let mut r = request();
    r.topic.kind = TopicKind::GitRepo {
        root_path: "/tmp".into(),
        default_remote: None,
        sync_mode: WorkspaceSyncMode::PreSyncedCheckout,
    };
    let mut n = node("a");
    n.telemetry.snapshot.capability_tags.clear();
    none(scheduler(vec![n]).select_at(&r, 1000));
    assert_eq!(scheduler(vec![node("a")]).select_at(&r, 1000), remote("a"));
}
#[test]
fn exclude_list_supports_spillover() {
    let mut r = request();
    r.exclude.push("a".into());
    assert_eq!(
        scheduler(vec![node("a"), node("b")]).select_at(&r, 1000),
        remote("b")
    );
}

#[test]
fn topic_tags_are_enforced_for_node_and_policy() {
    let mut r = request();
    r.topic.delegatable_tags.push("rust".into());
    let mut n = node("a");
    n.allow_tags.clear();
    none(scheduler(vec![n.clone()]).select_at(&r, 1000));
    n.allow_tags.push("rust".into());
    n.telemetry.snapshot.delegatable_tags.clear();
    none(scheduler(vec![n]).select_at(&r, 1000));
    assert_eq!(scheduler(vec![node("a")]).select_at(&r, 1000), remote("a"));
}

#[test]
fn reservations_are_atomic_across_connections() {
    use std::{
        sync::{Arc, Barrier},
        thread,
        time::Duration,
    };
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("scheduler.sqlite");
    let make_scheduler = || {
        let conn = Connection::open(&path).unwrap();
        conn.busy_timeout(Duration::from_secs(5)).unwrap();
        let s = MeshScheduler::new(conn).unwrap();
        s.set_nodes(vec![node("a")]);
        s
    };
    let a = make_scheduler();
    let b = make_scheduler();
    let barrier = Arc::new(Barrier::new(2));
    let threads: Vec<_> = [a, b]
        .into_iter()
        .enumerate()
        .map(|(index, scheduler)| {
            let barrier = Arc::clone(&barrier);
            thread::spawn(move || {
                barrier.wait();
                scheduler
                    .select_and_reserve_at(&request(), &format!("drone-{index}"), 1000)
                    .unwrap()
            })
        })
        .collect();
    let decisions: Vec<_> = threads.into_iter().map(|t| t.join().unwrap()).collect();
    assert_eq!(
        decisions
            .iter()
            .filter(|d| matches!(d, PlacementDecision::Remote(_)))
            .count(),
        1
    );
    assert_eq!(
        decisions
            .iter()
            .filter(|d| matches!(d, PlacementDecision::NoEligibleNode(_)))
            .count(),
        1
    );
}

#[test]
fn lightweight_with_topic_tags_requires_remote() {
    let mut r = request();
    r.lightweight = true;
    r.topic.delegatable_tags.push("rust".into());
    assert_eq!(scheduler(vec![node("a")]).select_at(&r, 1000), remote("a"));
}

#[test]
fn local_fallback_requires_local_vendors_and_capabilities() {
    let mut r = request();
    r.required_vendors.push("vendor".into());
    none(scheduler(vec![]).select_at(&r, 1000));
    r.local_capabilities.push("auth:git".into());
    none(scheduler(vec![]).select_at(&r, 1000));
    r.local_vendors.push("vendor".into());
    assert_eq!(
        scheduler(vec![]).select_at(&r, 1000),
        PlacementDecision::Local
    );
    r.pin = Some("remote".into());
    none(scheduler(vec![]).select_at(&r, 1000));
}

#[test]
fn local_fallback_rejects_delegation_tags() {
    let mut r = request();
    r.local_capabilities.push("auth:git".into());
    r.required_tags.push("rust".into());
    none(scheduler(vec![]).select_at(&r, 1000));
    r.required_tags.clear();
    r.topic.delegatable_tags.push("rust".into());
    none(scheduler(vec![]).select_at(&r, 1000));
}

#[test]
fn telemetry_task_id_reconciles_drone_reservation() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("reservations.sqlite");
    let s = MeshScheduler::new(Connection::open(&path).unwrap()).unwrap();
    let drone = uuid::Uuid::now_v7().to_string();
    s.reserve("a", &drone, 1000).unwrap();
    let mut telemetry = node("a").telemetry.snapshot;
    telemetry.active_tasks.push(ActiveTask {
        task_id: format!("main/{drone}"),
        attempt_id: 1,
        state: "running".into(),
    });
    s.reconcile_with_telemetry("a", &telemetry, 1000).unwrap();
    let conn = Connection::open(path).unwrap();
    let count: i64 = conn
        .query_row("SELECT count(*) FROM reservations", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 0);
}

#[test]
fn placement_reserves_capacity_and_retry_keeps_its_slot() {
    use noko_orchestrator::launcher::PlacementPort;
    let mut n = node("a");
    n.telemetry.received_at_ms = i64::try_from(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis(),
    )
    .unwrap();
    let scheduler = scheduler(vec![n]);
    let first = request();
    assert_eq!(scheduler.place(&first), remote("a"));
    assert_eq!(scheduler.place(&first), remote("a"));
    let mut second = request();
    second.drone_id = uuid::Uuid::now_v7().try_into().unwrap();
    none(scheduler.place(&second));
}
