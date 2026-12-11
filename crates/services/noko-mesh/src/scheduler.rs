//! Deterministic placement and expiring slot reservations.

use std::{
    collections::BTreeMap,
    sync::Mutex,
    time::{SystemTime, UNIX_EPOCH},
};

use noko_orchestrator::launcher::{PlacementDecision, PlacementPort, PlacementRequest};
use noko_tasks::{TopicKind, WorkspaceSyncMode};
use rusqlite::{Connection, params};

use crate::{heartbeat::PeerHealth, telemetry::CachedTelemetry};

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS reservations (env TEXT NOT NULL, drone TEXT NOT NULL, expires_at INTEGER NOT NULL, PRIMARY KEY(env, drone));";
const RESERVATION_TTL_MS: i64 = 60_000;

/// Current node data needed for placement, including independently authorized tags.
#[derive(Debug, Clone)]
pub struct PlacementNode {
    pub env_id: String,
    pub health: PeerHealth,
    pub telemetry: CachedTelemetry,
    pub allow_tags: Vec<String>,
    /// Whether the node already holds the requested workflow bundle.
    pub catalog_cache_hit: bool,
}

/// Scheduler state. The connection also persists reservations between restarts.
pub struct MeshScheduler {
    connection: Mutex<Connection>,
    nodes: Mutex<BTreeMap<String, PlacementNode>>,
}

impl MeshScheduler {
    /// Open the scheduler on an already initialized mesh database.
    pub fn open(path: &std::path::Path) -> rusqlite::Result<Self> {
        Self::new(Connection::open(path)?)
    }

    /// Opens a scheduler using an existing SQLite connection.
    pub fn new(connection: Connection) -> rusqlite::Result<Self> {
        connection.execute_batch(MIGRATION_SQL)?;
        Ok(Self {
            connection: Mutex::new(connection),
            nodes: Mutex::new(BTreeMap::new()),
        })
    }

    /// Replaces the current node view.
    pub fn set_nodes(&self, nodes: impl IntoIterator<Item = PlacementNode>) {
        if let Ok(mut current) = self.nodes.lock() {
            *current = nodes
                .into_iter()
                .map(|node| (node.env_id.clone(), node))
                .collect();
        }
    }

    /// Selects using an explicitly supplied clock value, in Unix milliseconds.
    pub fn select_at(&self, request: &PlacementRequest, now_ms: i64) -> PlacementDecision {
        let Ok(nodes) = self.nodes.lock() else {
            return unavailable();
        };
        let Ok(connection) = self.connection.lock() else {
            return unavailable();
        };
        select(request, now_ms, &nodes, &connection)
    }

    /// Atomically selects and reserves a remote slot. Local decisions need no reservation.
    pub fn select_and_reserve_at(
        &self,
        request: &PlacementRequest,
        drone: &str,
        now_ms: i64,
    ) -> rusqlite::Result<PlacementDecision> {
        let nodes = self
            .nodes
            .lock()
            .map_err(|_| rusqlite::Error::InvalidQuery)?;
        let mut connection = self
            .connection
            .lock()
            .map_err(|_| rusqlite::Error::InvalidQuery)?;
        let transaction =
            connection.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        transaction.execute("DELETE FROM reservations WHERE drone=?1", [drone])?;
        let decision = select(request, now_ms, &nodes, &transaction);
        if let PlacementDecision::Remote(env) = &decision {
            reserve_on(&transaction, env, drone, now_ms)?;
        }
        transaction.commit()?;
        Ok(decision)
    }

    /// Reserves a slot for an already admitted placement, replacing the same drone's reservation.
    pub fn reserve(&self, env: &str, drone: &str, now_ms: i64) -> rusqlite::Result<()> {
        let connection = self
            .connection
            .lock()
            .map_err(|_| rusqlite::Error::InvalidQuery)?;
        reserve_on(&connection, env, drone, now_ms)
    }

    /// Removes a reservation when the placement ends or is rejected.
    pub fn release(&self, env: &str, drone: &str) -> rusqlite::Result<()> {
        let connection = self
            .connection
            .lock()
            .map_err(|_| rusqlite::Error::InvalidQuery)?;
        connection.execute(
            "DELETE FROM reservations WHERE env=?1 AND drone=?2",
            params![env, drone],
        )?;
        Ok(())
    }

    /// Removes reservations visible in authoritative telemetry and expired reservations.
    pub fn reconcile_with_telemetry(
        &self,
        env: &str,
        telemetry: &crate::rpc::NodeTelemetry,
        now_ms: i64,
    ) -> rusqlite::Result<()> {
        let mut connection = self
            .connection
            .lock()
            .map_err(|_| rusqlite::Error::InvalidQuery)?;
        let tx = connection.transaction()?;
        tx.execute("DELETE FROM reservations WHERE expires_at<=?1", [now_ms])?;
        for task in &telemetry.active_tasks {
            // New reservations may use the drone id; older ones use the mesh task id.
            if let Ok(id) = task.task_id.parse::<crate::ids::MeshTaskId>() {
                tx.execute(
                    "DELETE FROM reservations WHERE env=?1 AND drone=?2",
                    params![env, id.drone.to_string()],
                )?;
            }
            tx.execute(
                "DELETE FROM reservations WHERE env=?1 AND drone=?2",
                params![env, task.task_id],
            )?;
        }
        tx.commit()
    }
}

impl PlacementPort for MeshScheduler {
    fn place(&self, request: &PlacementRequest) -> PlacementDecision {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis();
        self.select_and_reserve_at(
            request,
            &request.drone_id.to_string(),
            i64::try_from(now).unwrap_or(i64::MAX),
        )
        .unwrap_or_else(|_| unavailable())
    }
}

fn reserve_on(
    connection: &Connection,
    env: &str,
    drone: &str,
    now_ms: i64,
) -> rusqlite::Result<()> {
    connection.execute("INSERT INTO reservations(env, drone, expires_at) VALUES(?1,?2,?3) ON CONFLICT(env, drone) DO UPDATE SET expires_at=excluded.expires_at", params![env, drone, now_ms.saturating_add(RESERVATION_TTL_MS)])?;
    Ok(())
}

fn unavailable() -> PlacementDecision {
    PlacementDecision::NoEligibleNode("no eligible node".into())
}

fn select(
    request: &PlacementRequest,
    now_ms: i64,
    nodes: &BTreeMap<String, PlacementNode>,
    connection: &Connection,
) -> PlacementDecision {
    let local_eligible = request.local_eligible();
    if request.force_local {
        return if local_eligible {
            PlacementDecision::Local
        } else {
            unavailable()
        };
    }
    if request.lightweight && request.pin.is_none() && local_eligible {
        return PlacementDecision::Local;
    }
    if request
        .topic
        .allow_delegate_nodes
        .as_ref()
        .is_some_and(Vec::is_empty)
    {
        return if request.pin.is_none() && local_eligible {
            PlacementDecision::Local
        } else {
            unavailable()
        };
    }
    let mut best: Option<(&str, f64)> = None;
    for node in nodes.values() {
        if request.pin.as_ref().is_some_and(|pin| pin != &node.env_id)
            || request.exclude.contains(&node.env_id)
        {
            continue;
        }
        let t = &node.telemetry.snapshot;
        if !matches!(node.health, PeerHealth::Online { .. })
            || node.telemetry.is_stale(now_ms)
            || request
                .topic
                .allow_delegate_nodes
                .as_ref()
                .is_some_and(|allow| !allow.contains(&node.env_id))
        {
            continue;
        }
        if !request
            .required_tags
            .iter()
            .chain(request.topic.delegatable_tags.iter())
            .all(|tag| node.allow_tags.contains(tag) && t.delegatable_tags.contains(tag))
            || !request
                .required_capabilities
                .iter()
                .all(|tag| t.capability_tags.contains(tag))
        {
            continue;
        }
        let checkout = format!("checkout:{}", &request.topic.id.as_str()[6..]);
        let warm = t.capability_tags.contains(&checkout);
        if let TopicKind::GitRepo { sync_mode, .. } = &request.topic.kind
            && (*sync_mode == WorkspaceSyncMode::GitRemoteRef
                || (*sync_mode == WorkspaceSyncMode::PreSyncedCheckout && !warm))
        {
            continue;
        }
        let reserved: i64 = match connection.query_row(
            "SELECT count(*) FROM reservations WHERE env=?1 AND expires_at>?2 AND drone!=?3",
            params![node.env_id, now_ms, request.drone_id.to_string()],
            |row| row.get(0),
        ) {
            Ok(count) => count,
            Err(_) => continue,
        };
        if t.active_drones.saturating_add(reserved.max(0) as u64) >= t.max_drones {
            continue;
        }
        let mut quota = 0.0;
        let mut blocked = false;
        for vendor in &request.required_vendors {
            if let Some(q) = t.ai_quotas.iter().find(|q| &q.vendor == vendor) {
                if q.rate_limited || !q.remaining_ratio.is_finite() || q.remaining_ratio <= 0.0 {
                    blocked = true;
                    break;
                }
                quota += q.remaining_ratio.clamp(0.0, 1.0);
            } else {
                quota += 0.5;
            }
        }
        if blocked {
            continue;
        }
        let quota = if request.required_vendors.is_empty() {
            0.5
        } else {
            quota / request.required_vendors.len() as f64
        };
        let cpu = if t.cpu_utilization.is_finite() {
            t.cpu_utilization.clamp(0.0, 1.0)
        } else {
            1.0
        };
        let load = cpu.max(t.active_drones as f64 / t.max_drones as f64);
        let score = 0.4 * (1.0 - load)
            + 0.3 * quota
            + 0.15 * f64::from(warm)
            + 0.15 * f64::from(node.catalog_cache_hit);
        if best.is_none_or(|(_, old)| score > old) {
            best = Some((&node.env_id, score));
        }
    }
    best.map_or_else(
        || {
            if request.pin.is_none() && local_eligible {
                PlacementDecision::Local
            } else {
                unavailable()
            }
        },
        |(env, _)| PlacementDecision::Remote(env.to_owned()),
    )
}
