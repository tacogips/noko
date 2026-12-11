use noko_mesh::{
    rpc::{AiQuotaHeadroom, NodeRole},
    telemetry::{
        self, BoxFuture, CachedTelemetry, CapabilityConfig, HostMetrics, HostProbe, QuotaProbe,
        SnapshotInput, TelemetryError,
    },
};
use std::{collections::BTreeMap, path::Path};

struct Host;
impl HostProbe for Host {
    fn probe<'a>(&'a self, _: &'a Path) -> BoxFuture<'a, Result<HostMetrics, TelemetryError>> {
        Box::pin(async {
            Ok(HostMetrics {
                cpu_utilization: 0.1,
                memory_free_mib: 1,
                disk_free_mib: 2,
            })
        })
    }
}
struct Quota;
impl QuotaProbe for Quota {
    fn quotas(&self) -> BoxFuture<'_, Vec<AiQuotaHeadroom>> {
        Box::pin(async { vec![] })
    }
}
fn config() -> CapabilityConfig {
    CapabilityConfig {
        delegatable_tags: vec!["build".into()],
        toolchains: BTreeMap::new(),
        auth_secret_names: BTreeMap::new(),
        plugins: vec![],
        checkouts: BTreeMap::new(),
    }
}
async fn snapshot(c: &CapabilityConfig) -> noko_mesh::rpc::NodeTelemetry {
    telemetry::build_snapshot(
        &Host,
        &Quota,
        Path::new("/"),
        c,
        SnapshotInput {
            node_id: "node".into(),
            role: NodeRole::Sub,
            active_drones: 1,
            max_drones: 2,
            workflow_catalog_digest: String::new(),
            active_tasks: vec![],
            epoch: 1,
        },
    )
    .await
    .unwrap()
}
#[test]
fn headroom_from_windows_clamps() {
    for (value, expected) in [(-10.0, 1.0), (50.0, 0.5), (200.0, 0.0)] {
        assert_eq!(
            telemetry::headroom_from_windows("vendor", value, false, None).remaining_ratio,
            expected
        );
    }
}
#[test]
fn tag_validation_rejects_values() {
    for value in [
        "auth:foo=bar",
        "AUTH:foo",
        "has spaces",
        "",
        &"a".repeat(65),
    ] {
        assert!(telemetry::validate_tags(&[value.into()]).is_err());
    }
    assert!(telemetry::validate_tags(&vec!["a".into(); 65]).is_err());
}
#[tokio::test]
async fn telemetry_contains_no_secret_values() {
    let secret_value = "fixture-secret-value";
    let invalid_tag = format!("auth:token={secret_value}");
    assert!(telemetry::validate_tags(&[invalid_tag]).is_err());
    let mut c = config();
    c.auth_secret_names.insert("token".into(), true);
    let encoded = serde_json::to_string(&snapshot(&c).await).unwrap();
    assert!(!encoded.contains(secret_value));
    assert!(encoded.contains("auth:token"));
}
#[tokio::test]
async fn stale_telemetry_marked_after_45s() {
    let c = CachedTelemetry {
        snapshot: snapshot(&config()).await,
        received_at_ms: 1000,
    };
    assert!(!c.is_stale(46_000));
    assert!(c.is_stale(46_001));
}
#[test]
fn capability_tags_from_config() {
    let tmp = tempfile::tempdir().unwrap();
    let mut c = config();
    c.auth_secret_names.insert("token".into(), true);
    c.auth_secret_names.insert("absent".into(), false);
    c.plugins.push("plugin".into());
    c.toolchains.insert("rust".into(), tmp.path().to_owned());
    c.toolchains
        .insert("missing".into(), tmp.path().join("missing"));
    c.checkouts.insert("repo".into(), tmp.path().to_owned());
    let (_, tags) = c.tags().unwrap();
    assert_eq!(
        tags,
        ["auth:token", "checkout:repo", "plugin:plugin", "tool:rust"]
    );
}

#[tokio::test]
async fn cache_retains_latest_snapshot_and_policy() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("mesh.sqlite");
    let db = noko_mesh::db::open(&path, &noko_clock::SystemClock).unwrap();
    let cache = telemetry::TelemetryCache::new(db).unwrap();
    let mut newer = snapshot(&config()).await;
    newer.active_drones = 2;
    cache.put("env", &newer, 100).unwrap();
    cache.put("env", &snapshot(&config()).await, 99).unwrap();
    cache.set_policy("env", &["build".into()]).unwrap();
    drop(cache);
    let cache = telemetry::TelemetryCache::new(
        noko_mesh::db::open(&path, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    assert_eq!(cache.get("env").unwrap().unwrap().snapshot.active_drones, 2);
    assert_eq!(cache.policy("env").unwrap().unwrap(), ["build"]);
}

#[tokio::test]
async fn combined_tag_limit_applies_to_local_and_remote_snapshots() {
    let mut c = config();
    c.delegatable_tags = (0..33).map(|i| format!("tag{i}")).collect();
    c.plugins = (0..32).map(|i| format!("plugin{i}")).collect();
    assert!(c.tags().is_err());
    let mut remote = snapshot(&config()).await;
    remote.delegatable_tags = c.delegatable_tags;
    remote.capability_tags = c.plugins.iter().map(|s| format!("plugin:{s}")).collect();
    let dir = tempfile::tempdir().unwrap();
    let db = noko_mesh::db::open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("mesh.sqlite"),
        &noko_clock::SystemClock,
    )
    .unwrap();
    let cache = telemetry::TelemetryCache::new(db).unwrap();
    assert!(cache.put("env", &remote, 0).is_err());
    remote.capability_tags = vec!["auth:bad=value".into()];
    assert!(cache.put("env", &remote, 0).is_err());
}
