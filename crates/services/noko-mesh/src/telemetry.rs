//! Node resource and capability telemetry.
use crate::rpc::{ActiveTask, AiQuotaHeadroom, NodeRole, NodeTelemetry};
use noko_sqlitex::Database;
use rusqlite::{OptionalExtension, params};
use std::{
    collections::BTreeMap,
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
};

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS telemetry_cache (env TEXT PRIMARY KEY, snapshot TEXT NOT NULL, received_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS delegate_policy (env TEXT PRIMARY KEY, allow_tags TEXT NOT NULL);";
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

#[derive(Debug, thiserror::Error)]
pub enum TelemetryError {
    #[error("invalid or excessive capability tags")]
    InvalidTags,
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("host probe failed: {0}")]
    Probe(String),
}

#[derive(Debug, Clone, Copy)]
pub struct HostMetrics {
    pub cpu_utilization: f64,
    pub memory_free_mib: u64,
    pub disk_free_mib: u64,
}
pub trait HostProbe: Send + Sync {
    fn probe<'a>(
        &'a self,
        app_root: &'a Path,
    ) -> BoxFuture<'a, Result<HostMetrics, TelemetryError>>;
}
pub trait QuotaProbe: Send + Sync {
    fn quotas(&self) -> BoxFuture<'_, Vec<AiQuotaHeadroom>>;
}
#[derive(Debug, Default)]
pub struct SystemHostProbe;
impl HostProbe for SystemHostProbe {
    fn probe<'a>(
        &'a self,
        app_root: &'a Path,
    ) -> BoxFuture<'a, Result<HostMetrics, TelemetryError>> {
        Box::pin(async move {
            let (load, memory_free_mib) = host_metrics().await?;
            let cpus = std::thread::available_parallelism()?.get() as f64;
            let disk =
                rustix::fs::statvfs(app_root).map_err(|e| TelemetryError::Probe(e.to_string()))?;
            Ok(HostMetrics {
                cpu_utilization: (load / cpus).clamp(0.0, 1.0),
                memory_free_mib,
                disk_free_mib: disk.f_bavail.saturating_mul(disk.f_frsize) / 1_048_576,
            })
        })
    }
}
#[cfg(target_os = "linux")]
async fn host_metrics() -> Result<(f64, u64), TelemetryError> {
    let load = std::fs::read_to_string("/proc/loadavg")?;
    let mem = std::fs::read_to_string("/proc/meminfo")?;
    let load = load
        .split_whitespace()
        .next()
        .and_then(|v| v.parse().ok())
        .ok_or_else(|| TelemetryError::Probe("invalid load average".into()))?;
    let available = mem
        .lines()
        .find_map(|line| {
            line.strip_prefix("MemAvailable:")
                .and_then(|v| v.split_whitespace().next())
                .and_then(|v| v.parse::<u64>().ok())
        })
        .ok_or_else(|| TelemetryError::Probe("missing available memory".into()))?;
    Ok((load, available / 1024))
}
#[cfg(target_os = "macos")]
async fn host_metrics() -> Result<(f64, u64), TelemetryError> {
    use noko_clock::Clock;
    use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
    async fn run(path: &str, args: &[&str]) -> Result<String, TelemetryError> {
        let mut spec = CommandSpec::new(path);
        spec.args = args.iter().map(|s| (*s).to_owned()).collect();
        spec.inherit_env = false;
        spec.deadline = Some(noko_clock::SystemClock.now() + std::time::Duration::from_secs(2));
        spec.output_limit = Some(65536);
        let result = SystemProcessRunner
            .run(spec, tokio_util::sync::CancellationToken::new())
            .await
            .map_err(|e| TelemetryError::Probe(e.to_string()))?;
        if result.exit_code != 0 || result.truncated {
            return Err(TelemetryError::Probe("system utility failed".into()));
        }
        String::from_utf8(result.stdout).map_err(|e| TelemetryError::Probe(e.to_string()))
    }
    let load = run("/usr/sbin/sysctl", &["-n", "vm.loadavg"]).await?;
    let vm = run("/usr/bin/vm_stat", &[]).await?;
    let load = load
        .trim_matches(|c: char| c == '{' || c == '}' || c.is_whitespace())
        .split_whitespace()
        .next()
        .and_then(|v| v.parse().ok())
        .ok_or_else(|| TelemetryError::Probe("invalid load average".into()))?;
    let page_size = vm
        .lines()
        .next()
        .and_then(|s| s.split("page size of ").nth(1))
        .and_then(|s| s.split_whitespace().next())
        .and_then(|s| s.parse::<u64>().ok())
        .ok_or_else(|| TelemetryError::Probe("invalid page size".into()))?;
    let free = vm
        .lines()
        .filter_map(|s| {
            let (name, value) = s.split_once(':')?;
            if name == "Pages free" || name == "Pages inactive" || name == "Pages speculative" {
                value.trim().trim_end_matches('.').parse::<u64>().ok()
            } else {
                None
            }
        })
        .sum::<u64>();
    Ok((load, free.saturating_mul(page_size) / 1_048_576))
}
#[cfg(not(any(target_os = "linux", target_os = "macos")))]
async fn host_metrics() -> Result<(f64, u64), TelemetryError> {
    Err(TelemetryError::Probe("unsupported operating system".into()))
}

pub fn headroom_from_windows(
    vendor: impl Into<String>,
    max_utilization_pct: f64,
    limit_hit: bool,
    resets_at: Option<String>,
) -> AiQuotaHeadroom {
    AiQuotaHeadroom {
        vendor: vendor.into(),
        remaining_ratio: if max_utilization_pct.is_finite() {
            (1.0 - max_utilization_pct / 100.0).clamp(0.0, 1.0)
        } else {
            0.0
        },
        rate_limited: limit_hit,
        resets_at,
    }
}
pub fn validate_tags(tags: &[String]) -> Result<(), TelemetryError> {
    if tags.len() > 64
        || tags.iter().any(|s| {
            s.is_empty()
                || s.len() > 64
                || !s
                    .bytes()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || b":._-".contains(&c))
        })
    {
        return Err(TelemetryError::InvalidTags);
    }
    Ok(())
}
#[derive(Debug, Clone, Default)]
pub struct CapabilityConfig {
    pub delegatable_tags: Vec<String>,
    pub toolchains: BTreeMap<String, PathBuf>,
    pub auth_secret_names: BTreeMap<String, bool>,
    pub plugins: Vec<String>,
    pub checkouts: BTreeMap<String, PathBuf>,
}
impl CapabilityConfig {
    pub fn tags(&self) -> Result<(Vec<String>, Vec<String>), TelemetryError> {
        validate_tags(&self.delegatable_tags)?;
        let mut tags = Vec::new();
        for (name, present) in &self.auth_secret_names {
            if *present {
                tags.push(format!("auth:{name}"));
            }
        }
        for name in &self.plugins {
            tags.push(format!("plugin:{name}"));
        }
        for (name, path) in &self.toolchains {
            if path.is_absolute() && path.exists() {
                tags.push(format!("tool:{name}"));
            }
        }
        for (slug, path) in &self.checkouts {
            if path.exists() {
                tags.push(format!("checkout:{slug}"));
            }
        }
        tags.sort();
        tags.dedup();
        validate_tags(&tags)?;
        if self.delegatable_tags.len() + tags.len() > 64 {
            return Err(TelemetryError::InvalidTags);
        }
        Ok((self.delegatable_tags.clone(), tags))
    }
}
#[derive(Debug, Clone)]
pub struct SnapshotInput {
    pub node_id: String,
    pub role: NodeRole,
    pub active_drones: u64,
    pub max_drones: u64,
    pub workflow_catalog_digest: String,
    pub active_tasks: Vec<ActiveTask>,
    pub epoch: u64,
}
pub async fn build_snapshot(
    host: &dyn HostProbe,
    quota: &dyn QuotaProbe,
    app_root: &Path,
    config: &CapabilityConfig,
    input: SnapshotInput,
) -> Result<NodeTelemetry, TelemetryError> {
    let (delegatable_tags, capability_tags) = config.tags()?;
    let metrics = host.probe(app_root).await?;
    let toolchains = capability_tags
        .iter()
        .filter_map(|s| s.strip_prefix("tool:").map(str::to_owned))
        .collect();
    Ok(NodeTelemetry {
        node_id: input.node_id,
        role: input.role,
        cpu_utilization: metrics.cpu_utilization,
        memory_free_mib: metrics.memory_free_mib,
        disk_free_mib: metrics.disk_free_mib,
        active_drones: input.active_drones,
        max_drones: input.max_drones,
        delegatable_tags,
        capability_tags,
        toolchains,
        ai_quotas: quota.quotas().await,
        workflow_catalog_digest: input.workflow_catalog_digest,
        active_tasks: input.active_tasks,
        epoch: input.epoch,
    })
}
#[derive(Debug, Clone)]
pub struct CachedTelemetry {
    pub snapshot: NodeTelemetry,
    pub received_at_ms: i64,
}
impl CachedTelemetry {
    pub fn is_stale(&self, now_ms: i64) -> bool {
        now_ms.saturating_sub(self.received_at_ms) > 45_000
    }
}
pub struct TelemetryCache {
    db: Database,
}
impl TelemetryCache {
    pub fn new(db: Database) -> Result<Self, TelemetryError> {
        db.connection().execute_batch(MIGRATION_SQL)?;
        Ok(Self { db })
    }
    pub fn put(
        &self,
        env: &str,
        snapshot: &NodeTelemetry,
        received_at_ms: i64,
    ) -> Result<(), TelemetryError> {
        validate_tags(&snapshot.delegatable_tags)?;
        validate_tags(&snapshot.capability_tags)?;
        if snapshot.delegatable_tags.len() + snapshot.capability_tags.len() > 64 {
            return Err(TelemetryError::InvalidTags);
        }
        let json = serde_json::to_string(snapshot)?;
        self.db.connection().execute("INSERT INTO telemetry_cache VALUES (?1,?2,?3) ON CONFLICT(env) DO UPDATE SET snapshot=excluded.snapshot, received_at=excluded.received_at WHERE excluded.received_at >= telemetry_cache.received_at", params![env,json,received_at_ms])?;
        Ok(())
    }
    pub fn get(&self, env: &str) -> Result<Option<CachedTelemetry>, TelemetryError> {
        let row: Option<(String, i64)> = self
            .db
            .connection()
            .query_row(
                "SELECT snapshot,received_at FROM telemetry_cache WHERE env=?1",
                [env],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        row.map(|(json, received_at_ms)| {
            Ok(CachedTelemetry {
                snapshot: serde_json::from_str(&json)?,
                received_at_ms,
            })
        })
        .transpose()
    }
    pub fn set_policy(&self, env: &str, allow_tags: &[String]) -> Result<(), TelemetryError> {
        validate_tags(allow_tags)?;
        self.db.connection().execute("INSERT INTO delegate_policy VALUES (?1,?2) ON CONFLICT(env) DO UPDATE SET allow_tags=excluded.allow_tags", params![env,serde_json::to_string(allow_tags)?])?;
        Ok(())
    }
    pub fn policy(&self, env: &str) -> Result<Option<Vec<String>>, TelemetryError> {
        let row: Option<String> = self
            .db
            .connection()
            .query_row(
                "SELECT allow_tags FROM delegate_policy WHERE env=?1",
                [env],
                |r| r.get(0),
            )
            .optional()?;
        row.map(|s| serde_json::from_str(&s).map_err(Into::into))
            .transpose()
    }
}
