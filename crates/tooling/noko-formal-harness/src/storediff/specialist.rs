//! Differential checks for specialist store task version and capacity behavior.
//!
//! The Lean task model only contains version, owner and activity; the public
//! SQLite API additionally validates task state and records an outbox event.
use noko_sqlitex::turso::params;
use std::{path::Path, time::Duration};

use chrono::{DateTime, Utc};
use serde_json::{Value, json};

use crate::{
    pool::OraclePool,
    protocol::{OracleReply, OracleRequest},
};
use noko_specialist::store::{SpecialistError, SqliteSpecialistStore, TaskState};

fn query(pool: &OraclePool, function: &str, args: Value) -> Result<Value, String> {
    let request = OracleRequest {
        id: 0,
        module: "Core.SpecialistStore".into(),
        function: function.into(),
        args,
    };
    match pool.request(&request).map_err(|e| format!("oracle: {e}"))? {
        OracleReply::Ok { result, .. } => Ok(result),
        OracleReply::Err { error, .. } => Err(format!("oracle: {error}")),
    }
}

fn rows(db: &noko_store_sqlite::SqliteStore) -> Result<Vec<Value>, String> {
    db.transaction(|tx| {
        let mut stmt = tx.connection().prepare(
            "SELECT version, COALESCE(owner,''), state IN ('queued','running','needs_clarification','cancel_requested') FROM specialist_tasks ORDER BY task_id"
        ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        let values = stmt.query_map([], |row| {
            Ok(json!({"version": row.get::<_, i64>(0)?.to_string(), "owner": row.get::<_, String>(1)?, "active": row.get::<_, i64>(2).map(|v| v != 0)?}))
        }).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        values.collect::<Result<Vec<_>, _>>().map_err(|e| noko_session::StoreError::Backend(e.to_string()))
    }).map_err(|e| format!("store: {e}"))
}

// Preserve all modeled tables when checking rejected operations, including
// trigger-generated outbox rows. SQLite's JSON encoding preserves integers.
fn snapshot(db: &noko_store_sqlite::SqliteStore) -> Result<Vec<Vec<String>>, String> {
    const QUERIES: &[&str] = &[
        "SELECT json_object('id',task_id,'principal',principal,'hash',hex(request_hash),'owner',owner,'state',state,'version',version,'created_at',created_at,'capacity_wait',capacity_wait,'event_at',event_at) FROM specialist_tasks ORDER BY task_id",
        "SELECT json_object('id',dispatch_id,'task',task_id,'child',child_session_id,'state',state,'phase',launch_phase) FROM specialist_dispatches ORDER BY dispatch_id",
        "SELECT json_object('seq',seq,'task',task_id,'destination',destination,'payload',payload,'created_at',created_at,'state',state,'generation',generation,'next_retry_at',next_retry_at,'stale_after',stale_after,'event_id',event_id,'account_id',account_id,'actor_id',actor_id,'room_id',room_id,'thread_id',thread_id,'operation',operation,'receipt',remote_receipt_id) FROM specialist_outbox ORDER BY seq",
        "SELECT json_object('name',name,'holder',holder,'generation',generation,'stale_after',stale_after) FROM specialist_service_leases ORDER BY name",
    ];
    db.transaction(|tx| {
        QUERIES
            .iter()
            .map(|sql| {
                let mut stmt = tx
                    .connection()
                    .prepare(sql)
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                let rows = stmt
                    .query_map([], |row| row.get::<_, String>(0))
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                rows.collect::<Result<Vec<_>, _>>()
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
            })
            .collect()
    })
    .map_err(|e| format!("store: {e}"))
}

fn outbox_projection(
    db: &noko_store_sqlite::SqliteStore,
    seq: i64,
    now: i64,
) -> Result<Value, String> {
    let (state, generation, retry): (String, i64, Option<String>) = db
        .transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT state,generation,next_retry_at FROM specialist_outbox WHERE seq=?1",
                    params![seq],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .map_err(|e| format!("store: {e}"))?;
    let kind = match state.as_str() {
        "pending" => "pending",
        "delivered" => "delivered",
        "uncertain" => "uncertain",
        "delivering" => {
            let mut value = json!({"kind":"delivering","fields":{"gen":generation.to_string()}});
            value.sort_all_objects();
            return Ok(value);
        }
        "retryable_failure" => {
            let deadline = DateTime::parse_from_rfc3339(
                retry.as_deref().ok_or("store: retry deadline missing")?,
            )
            .map_err(|e| format!("store: {e}"))?
            .timestamp();
            if now >= deadline {
                "pending"
            } else {
                "uncertain"
            }
        }
        other => return Err(format!("store: unsupported outbox state {other}")),
    };
    let mut value = json!({"kind":kind,"fields":{}});
    value.sort_all_objects();
    Ok(value)
}

/// SQLite requires adjacent launch phases, while Lean accepts any increase.
pub const SPECIALIST_DIVERGENCES: &[(&str, &str)] = &[
    (
        "launch_requires_adjacent_phase",
        "SQLite requires adjacent launch phases; the model accepts any strictly increasing phase",
    ),
    (
        "delivery_fail_model_gap",
        "Lean has no fail-delivery transition; the adapter applies the documented SQLite fence and due retry rule",
    ),
    (
        "delivery_reconcile_model_gap",
        "Lean has no reconciliation transition; the adapter applies the documented uncertain-state and receipt rules",
    ),
    (
        "retryable_failure_deadline",
        "SQLite delays retryable failures until next_retry_at; the model has no timed retry state",
    ),
];

fn dispatch_phase(db: &noko_store_sqlite::SqliteStore) -> Result<Value, String> {
    let rank: i64 = db
        .transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT launch_phase FROM specialist_dispatches WHERE dispatch_id='dispatch'",
                    [],
                    |r| r.get(0),
                )
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .map_err(|e| format!("store: {e}"))?;
    let kind = match rank {
        0 => "preflighted",
        1 => "launchAuthorized",
        2 => "monitorBound",
        3 => "nodeStarted",
        _ => return Err("store: invalid launch phase".into()),
    };
    Ok(json!({"kind":kind,"fields":{}}))
}

mod lease_replay;
mod projection;
pub use lease_replay::{LeaseOp, LeaseStore, generate};

mod live;
pub use live::{
    compare_delivery_operations, compare_launch_operations, compare_lease_operations,
    compare_task_operations,
};

/// A dispatch launch-phase mutation in the replay corpus.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum DispatchOp {
    Advance { phase: i64 },
    Reopen,
}

fn dispatch_snapshot(phase: &str) -> super::LogicalSnapshot {
    let mut state = projection::empty_snapshot();
    let mut row = super::LogicalRow::new();
    row.insert("phase".into(), super::CanonValue::Text(phase.into()));
    row.insert(
        "status".into(),
        super::CanonValue::Text(
            if phase == "nodeStarted" {
                "launched"
            } else {
                "prepared"
            }
            .into(),
        ),
    );
    state.tables.insert("dispatches".into(), vec![row]);
    state
}
fn phase_name(phase: i64) -> Result<&'static str, String> {
    match phase {
        0 => Ok("preflighted"),
        1 => Ok("launchAuthorized"),
        2 => Ok("monitorBound"),
        3 => Ok("nodeStarted"),
        _ => Err("store: invalid phase".into()),
    }
}
/// SQLite fixture for replaying projected dispatch mutations.
pub struct DispatchStore {
    _root: tempfile::TempDir,
    db: noko_store_sqlite::SqliteStore,
}
impl DispatchStore {
    /// Seed a prepared dispatch at the preflighted phase.
    pub fn new() -> Result<Self, String> {
        let root = tempfile::tempdir().map_err(|e| format!("store: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
                .map_err(|e| format!("store: {e}"))?;
        }
        let path = root
            .path()
            .canonicalize()
            .map_err(|e| format!("store: {e}"))?;
        let db = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&path).map_err(|e| format!("store: {e}"))?,
        );
        let store = SqliteSpecialistStore::new(&db);
        store.init_schema().map_err(|e| format!("store: {e}"))?;
        let now = DateTime::from_timestamp(1, 0).ok_or("store: invalid time")?;
        let id = noko_session::SessionId::new("child").map_err(|e| format!("store: {e}"))?;
        let child = noko_session::SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id,
            parent_session_id: None,
            workflow_id: noko_workflow::model::WorkflowId::new("workflow")
                .map_err(|e| format!("store: {e}"))?,
            status: noko_session::SessionStatus::Created,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        store
            .reserve_dispatch("dispatch", "task", &child)
            .map_err(|e| format!("store: {e}"))?;
        Ok(Self { _root: root, db })
    }
}
impl super::StoreAdapter for DispatchStore {
    type Op = DispatchOp;
    fn apply(&mut self, op: &DispatchOp) -> Result<Value, String> {
        use noko_specialist::dispatch::LaunchPhase;
        let store = SqliteSpecialistStore::new(&self.db);
        let result = match *op {
            DispatchOp::Reopen => store.reopen_unstarted("dispatch"),
            DispatchOp::Advance { phase } => {
                let phase = match phase {
                    0 => LaunchPhase::Preflighted,
                    1 => LaunchPhase::LaunchAuthorized,
                    2 => LaunchPhase::MonitorBound,
                    3 => LaunchPhase::NodeStarted,
                    _ => return Err("store: invalid phase".into()),
                };
                store.advance_launch_phase("dispatch", phase)
            }
        };
        result.map_err(|e| match e {
            SpecialistError::InvalidLaunchPhase => "invalid_launch_phase".into(),
            SpecialistError::InvalidTransition => "invalid_transition".into(),
            other => format!("store: {other}"),
        })?;
        Ok(Value::Null)
    }
    fn snapshot(&self) -> Result<super::LogicalSnapshot, String> {
        projection::store_snapshot(&self.db)
    }
}
struct DispatchOracle {
    pool: OraclePool,
    phase: String,
}
impl super::RelOracle for DispatchOracle {
    type Op = DispatchOp;
    fn apply(&mut self, op: &DispatchOp) -> Result<Value, String> {
        if matches!(op, DispatchOp::Reopen) {
            let state = if self.phase == "nodeStarted" {
                "launched"
            } else {
                "prepared"
            };
            let can_reopen = query(
                &self.pool,
                "canRelaunch",
                json!({"s":{"kind":state,"fields":{}}}),
            )?;
            if can_reopen != json!(true) {
                return Err("invalid_transition".into());
            }
            self.phase = "preflighted".into();
            return Ok(Value::Null);
        }
        let DispatchOp::Advance { phase } = *op else {
            unreachable!()
        };
        let next = phase_name(phase)?;
        let result = query(
            &self.pool,
            "advanceLaunchPhase",
            json!({"cur":{"kind":self.phase,"fields":{}},"next":{"kind":next,"fields":{}}}),
        )?;
        if result.is_null() {
            return Err("invalid_launch_phase".into());
        }
        self.phase = result["kind"]
            .as_str()
            .ok_or("oracle: invalid phase")?
            .to_owned();
        Ok(Value::Null)
    }
    fn snapshot(&self) -> super::LogicalSnapshot {
        dispatch_snapshot(&self.phase)
    }
}
fn append_dispatch(root: &Path, oracle: &Path) -> Result<(), String> {
    use super::{RelOracle, StoreAdapter};
    let mut store = DispatchStore::new()?;
    let mut model = DispatchOracle {
        pool: OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
            .map_err(|e| format!("oracle: {e}"))?,
        phase: "preflighted".into(),
    };
    let mut steps = Vec::new();
    let ops = [
        DispatchOp::Advance { phase: 0 },
        DispatchOp::Advance { phase: 1 },
        DispatchOp::Advance { phase: 1 },
        DispatchOp::Reopen,
        DispatchOp::Advance { phase: 1 },
        DispatchOp::Advance { phase: 2 },
        DispatchOp::Advance { phase: 3 },
        DispatchOp::Reopen,
    ];
    for op in ops {
        let before = store.snapshot()?;
        let full_before = snapshot(&store.db)?;
        let actual = store.apply(&op);
        let expected = model.apply(&op);
        if actual.is_err() && snapshot(&store.db)? != full_before {
            return Err("rejected dispatch operation changed a specialist table".into());
        }
        let actual_state = store.snapshot()?;
        let state = model.snapshot();
        if actual != expected
            || actual_state != state
            || (actual.is_err() && actual_state != before)
        {
            return Err(format!(
                "dispatch replay mismatch: {actual:?} {expected:?} {actual_state:?} {state:?}"
            ));
        }
        steps.push(super::transcript::Step {
            op,
            error: expected.err(),
            snapshot: state,
            divergence: None,
        });
    }
    let transcript = super::transcript::Transcript {
        seed: "dispatch-1".into(),
        starting_fixture: Some("prepared dispatch at preflighted phase".into()),
        steps,
    };
    let dir = root.join("testdata/formal/storediff");
    let file = dir.join("specialist.jsonl");
    let mut lines = std::fs::read_to_string(&file).map_err(|e| e.to_string())?;
    lines.push_str(&serde_json::to_string(&transcript).map_err(|e| e.to_string())?);
    lines.push('\n');
    let mut store = DispatchStore::new()?;
    let mut model = DispatchOracle {
        pool: OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
            .map_err(|e| format!("oracle: {e}"))?,
        phase: "preflighted".into(),
    };
    let op = DispatchOp::Advance { phase: 2 };
    let before = store.snapshot()?;
    let actual = store.apply(&op);
    let expected = model.apply(&op);
    let after = store.snapshot()?;
    let state = model.snapshot();
    if actual.as_ref().err().map(String::as_str) != Some("invalid_launch_phase")
        || expected.is_err()
        || after != before
        || state == after
    {
        return Err("launch phase divergence no longer matches its catalog entry".into());
    }
    let divergence = super::transcript::Transcript {
        seed: "dispatch-skip".into(),
        starting_fixture: Some("prepared dispatch at preflighted phase".into()),
        steps: vec![super::transcript::Step {
            op,
            error: expected.err(),
            snapshot: state,
            divergence: Some(super::transcript::Divergence {
                name: "launch_requires_adjacent_phase".into(),
                store_error: actual.err(),
                store_snapshot: after,
            }),
        }],
    };
    lines.push_str(&serde_json::to_string(&divergence).map_err(|e| e.to_string())?);
    lines.push('\n');
    let manifest = json!({"store":"specialist","sequences":3,"sha256":crate::manifest::sha256(lines.as_bytes()),"coverage":"lease takeover, renewal, release and dispatch launch phases","incomplete":true});
    std::fs::write(file, lines).map_err(|e| e.to_string())?;
    std::fs::write(
        dir.join("specialist.manifest.json"),
        format!(
            "{}\n",
            crate::storediff::transcript::manifest_json(manifest).map_err(|e| e.to_string())?
        ),
    )
    .map_err(|e| e.to_string())?;
    Ok(())
}

/// Fenced delivery completion for the replay corpus.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum DeliveryOp {
    Complete { generation: i64 },
    Fail { generation: i64 },
    FailBeforeDeadline { generation: i64 },
    Begin,
    Fence,
    Reconcile { delivered: bool },
}
fn delivery_snapshot(status: &Value) -> super::LogicalSnapshot {
    let mut state = super::LogicalSnapshot::default();
    let mut row = super::LogicalRow::new();
    row.insert(
        "status".into(),
        super::CanonValue::Text(crate::canon::canonical_json(status)),
    );
    state.tables.insert("outbox".into(), vec![row]);
    let mut task = super::LogicalRow::new();
    task.insert("version".into(), super::CanonValue::Int("0".into()));
    task.insert("owner".into(), super::CanonValue::Text(String::new()));
    task.insert("active".into(), super::CanonValue::Int("1".into()));
    state.tables.insert("tasks".into(), vec![task]);
    state.tables.insert("dispatches".into(), vec![]);
    state.tables.insert("service_leases".into(), vec![]);
    state
}
/// Real SQLite outbox fixture, seeded with one delivering event.
pub struct DeliveryStore {
    _root: tempfile::TempDir,
    db: noko_store_sqlite::SqliteStore,
    seq: i64,
    projection_time: i64,
}
impl DeliveryStore {
    /// Create a single delivering outbox row with generation one.
    pub fn new() -> Result<Self, String> {
        let root = tempfile::tempdir().map_err(|e| format!("store: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
                .map_err(|e| format!("store: {e}"))?;
        }
        let path = root
            .path()
            .canonicalize()
            .map_err(|e| format!("store: {e}"))?;
        let db = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&path).map_err(|e| format!("store: {e}"))?,
        );
        let store = SqliteSpecialistStore::new(&db);
        store.init_schema().map_err(|e| format!("store: {e}"))?;
        let time = DateTime::from_timestamp(1, 0).ok_or("store: invalid time")?;
        store
            .ingest_request("task", "principal", b"request", time)
            .map_err(|e| format!("store: {e}"))?;
        let head = store
            .select_outbox_head("task", "principal", time)
            .map_err(|e| format!("store: {e}"))?
            .ok_or("store: missing outbox head")?;
        store
            .begin_delivery(&head, time, time)
            .map_err(|e| format!("store: {e}"))?
            .ok_or("store: begin delivery failed")?;
        Ok(Self {
            _root: root,
            db,
            seq: head.seq,
            projection_time: 3,
        })
    }
}
impl super::StoreAdapter for DeliveryStore {
    type Op = DeliveryOp;
    fn apply(&mut self, op: &DeliveryOp) -> Result<Value, String> {
        let store = SqliteSpecialistStore::new(&self.db);
        let time = |n| DateTime::from_timestamp(n, 0).ok_or("store: invalid time".to_owned());
        match *op {
            DeliveryOp::Complete { generation } => store
                .complete_delivery(self.seq, generation)
                .map_err(|e| match e {
                    SpecialistError::DeliveryFence => "delivery_fence".into(),
                    other => format!("store: {other}"),
                })?,
            DeliveryOp::Fail { generation } | DeliveryOp::FailBeforeDeadline { generation } => {
                if !store
                    .fail_delivery(self.seq, generation, time(1)?, Some(2))
                    .map_err(|e| format!("store: {e}"))?
                {
                    return Err("delivery_fence".into());
                }
                if matches!(op, DeliveryOp::FailBeforeDeadline { .. }) {
                    self.projection_time = 2;
                }
            }
            DeliveryOp::Begin => {
                let head = store
                    .select_outbox_head("task", "principal", time(3)?)
                    .map_err(|e| format!("store: {e}"))?
                    .ok_or("delivery_fence")?;
                store
                    .begin_delivery(&head, time(3)?, time(3)?)
                    .map_err(|e| format!("store: {e}"))?
                    .ok_or("delivery_fence")?;
                self.projection_time = 3;
            }
            DeliveryOp::Fence => {
                if store
                    .fence_stale_delivering(time(4)?)
                    .map_err(|e| format!("store: {e}"))?
                    == 0
                {
                    return Err("delivery_fence".into());
                }
            }
            DeliveryOp::Reconcile { delivered } => {
                if !store
                    .reconcile_uncertain(self.seq, delivered)
                    .map_err(|e| format!("store: {e}"))?
                {
                    return Err("reconcile_rejected".into());
                }
            }
        }
        Ok(Value::Null)
    }
    fn snapshot(&self) -> Result<super::LogicalSnapshot, String> {
        projection::store_snapshot_at(&self.db, self.projection_time)
    }
}
struct DeliveryOracle {
    pool: OraclePool,
    status: Value,
    generation: i64,
}
impl super::RelOracle for DeliveryOracle {
    type Op = DeliveryOp;
    fn apply(&mut self, op: &DeliveryOp) -> Result<Value, String> {
        match *op {
            DeliveryOp::Complete { generation } => {
                let result = query(
                    &self.pool,
                    "completeDelivery",
                    json!({"gen":generation.to_string(),"st":self.status}),
                )?;
                if result[1] != json!(true) {
                    return Err("delivery_fence".into());
                }
                self.status = result[0].clone();
            }
            DeliveryOp::Fail { generation } | DeliveryOp::FailBeforeDeadline { generation } => {
                // The model has no fail transition. Apply the documented fence
                // rule to the model's current delivery state and generation.
                if self.status["kind"] != "delivering"
                    || self.status["fields"]["gen"]
                        .as_str()
                        .and_then(|value| value.parse::<i64>().ok())
                        != Some(generation)
                {
                    return Err("delivery_fence".into());
                }
                self.status = json!({"kind":"pending","fields":{}});
                if query(&self.pool, "canAutoRetry", json!({"_a":self.status}))? != json!(true) {
                    return Err("oracle: pending retry denied".into());
                }
            }
            DeliveryOp::Begin => {
                let result = query(
                    &self.pool,
                    "selectHeadOfLine",
                    json!({"_a":[{"status":self.status}]}),
                )?;
                if result.is_null() {
                    return Err("delivery_fence".into());
                }
                self.generation = self
                    .generation
                    .checked_add(1)
                    .ok_or("oracle: generation overflow")?;
                self.status =
                    json!({"kind":"delivering","fields":{"gen":self.generation.to_string()}});
            }
            DeliveryOp::Fence => {
                let next = query(
                    &self.pool,
                    "fenceStaleDelivering",
                    json!({"_a":self.status}),
                )?;
                if next == self.status {
                    return Err("delivery_fence".into());
                }
                self.status = next;
            }
            DeliveryOp::Reconcile { delivered } => {
                // The model has no reconcile transition. A receipt may settle
                // only an uncertain event; all other attempts are rejected.
                if !delivered || self.status["kind"] != "uncertain" {
                    return Err("reconcile_rejected".into());
                }
                if query(&self.pool, "canAutoRetry", json!({"_a":self.status}))? != json!(false) {
                    return Err("oracle: uncertain state retryable".into());
                }
                self.status = json!({"kind":"delivered","fields":{}});
            }
        }
        Ok(Value::Null)
    }
    fn snapshot(&self) -> super::LogicalSnapshot {
        delivery_snapshot(&self.status)
    }
}
fn append_delivery(root: &Path, oracle: &Path) -> Result<(), String> {
    use super::{RelOracle, StoreAdapter};
    let mut store = DeliveryStore::new()?;
    let mut model = DeliveryOracle {
        pool: OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
            .map_err(|e| format!("oracle: {e}"))?,
        status: json!({"kind":"delivering","fields":{"gen":"1"}}),
        generation: 1,
    };
    let mut steps = Vec::new();
    let ops = [
        DeliveryOp::Complete { generation: 0 },
        DeliveryOp::Fail { generation: 0 },
        DeliveryOp::FailBeforeDeadline { generation: 1 },
        DeliveryOp::Begin,
        DeliveryOp::Complete { generation: 1 },
        DeliveryOp::Fence,
        DeliveryOp::Reconcile { delivered: false },
        DeliveryOp::Reconcile { delivered: true },
        DeliveryOp::Reconcile { delivered: true },
        DeliveryOp::Fence,
        DeliveryOp::Complete { generation: 2 },
    ];
    for op in ops {
        let before = store.snapshot()?;
        let full_before = snapshot(&store.db)?;
        let actual = store.apply(&op);
        let expected = model.apply(&op);
        if actual.is_err() && snapshot(&store.db)? != full_before {
            return Err("rejected delivery operation changed a specialist table".into());
        }
        let after = store.snapshot()?;
        let state = model.snapshot();
        let deadline_divergence = matches!(op, DeliveryOp::FailBeforeDeadline { .. });
        if actual != expected
            || (!deadline_divergence && after != state)
            || (deadline_divergence && (actual.is_err() || after == state))
            || (actual.is_err() && after != before)
        {
            return Err(format!(
                "delivery replay mismatch: {actual:?} {expected:?} {after:?} {state:?}"
            ));
        }
        let divergence = deadline_divergence.then(|| super::transcript::Divergence {
            name: "retryable_failure_deadline".into(),
            store_error: None,
            store_snapshot: after,
        });
        steps.push(super::transcript::Step {
            op,
            error: expected.err(),
            snapshot: state,
            divergence,
        });
    }
    let transcript = super::transcript::Transcript {
        seed: "delivery-1".into(),
        starting_fixture: Some("outbox delivery generation 1".into()),
        steps,
    };
    let dir = root.join("testdata/formal/storediff");
    let file = dir.join("specialist.jsonl");
    let mut lines = std::fs::read_to_string(&file).map_err(|e| e.to_string())?;
    lines.push_str(&serde_json::to_string(&transcript).map_err(|e| e.to_string())?);
    lines.push('\n');
    let manifest = json!({"store":"specialist","sequences":4,"sha256":crate::manifest::sha256(lines.as_bytes()),"coverage":"lease takeover, renewal, release; dispatch launch phases; outbox selection, begin, failure, fence, reconciliation and completion","incomplete":true});
    std::fs::write(file, lines).map_err(|e| e.to_string())?;
    std::fs::write(
        dir.join("specialist.manifest.json"),
        format!(
            "{}\n",
            crate::storediff::transcript::manifest_json(manifest).map_err(|e| e.to_string())?
        ),
    )
    .map_err(|e| e.to_string())?;
    Ok(())
}

/// Stateful task operations in the replay corpus.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum TaskOp {
    Claim { version: i64, capacity: i64 },
    Transition { version: i64 },
    MarkWait { version: i64 },
    ReopenCapacity { version: i64 },
}
fn task_snapshot(row: &Value, outbox: &[Value]) -> super::LogicalSnapshot {
    let mut state = super::LogicalSnapshot::default();
    let mut logical = super::LogicalRow::new();
    logical.insert(
        "version".into(),
        super::CanonValue::Int(row["version"].as_str().unwrap_or_default().to_owned()),
    );
    logical.insert(
        "owner".into(),
        super::CanonValue::Text(row["owner"].as_str().unwrap_or_default().to_owned()),
    );
    logical.insert(
        "active".into(),
        super::CanonValue::Int(
            if row["active"] == json!(true) {
                "1"
            } else {
                "0"
            }
            .into(),
        ),
    );
    state.tables.insert("tasks".into(), vec![logical]);
    state.tables.insert(
        "outbox".into(),
        outbox
            .iter()
            .map(|status| {
                let mut row = super::LogicalRow::new();
                row.insert(
                    "status".into(),
                    super::CanonValue::Text(crate::canon::canonical_json(status)),
                );
                row
            })
            .collect(),
    );
    state.tables.insert("dispatches".into(), vec![]);
    state.tables.insert("service_leases".into(), vec![]);
    state.normalize();
    state
}
/// SQLite fixture seeded with a queued specialist task.
pub struct TaskStore {
    _root: tempfile::TempDir,
    db: noko_store_sqlite::SqliteStore,
}
impl TaskStore {
    /// Initialize the task fixture.
    pub fn new() -> Result<Self, String> {
        let root = tempfile::tempdir().map_err(|e| format!("store: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
                .map_err(|e| format!("store: {e}"))?;
        }
        let path = root
            .path()
            .canonicalize()
            .map_err(|e| format!("store: {e}"))?;
        let db = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&path).map_err(|e| format!("store: {e}"))?,
        );
        let store = SqliteSpecialistStore::new(&db);
        store.init_schema().map_err(|e| format!("store: {e}"))?;
        let now = DateTime::from_timestamp(1, 0).ok_or("store: invalid time")?;
        store
            .ingest_request("task", "principal", b"request", now)
            .map_err(|e| format!("store: {e}"))?;
        Ok(Self { _root: root, db })
    }
}
impl super::StoreAdapter for TaskStore {
    type Op = TaskOp;
    fn apply(&mut self, op: &TaskOp) -> Result<Value, String> {
        let store = SqliteSpecialistStore::new(&self.db);
        let now = DateTime::from_timestamp(1, 0).ok_or("store: invalid time")?;
        let result = match *op {
            TaskOp::Claim { version, capacity } => {
                store.claim("task", version, "owner", capacity, now)
            }
            TaskOp::MarkWait { version } => store.immediate(|tx| {
                noko_specialist::store::mark_capacity_wait_tx(tx, "task", version, now)
            }),
            TaskOp::ReopenCapacity { version } => store.reopen_capacity_wait("task", version, now),
            TaskOp::Transition { version } => {
                store.transition("task", version, TaskState::Queued, TaskState::Running, now)
            }
        };
        result.map_err(|e| match e {
            SpecialistError::TaskVersionConflict => "version_conflict".into(),
            SpecialistError::CapacityExceeded => "capacity_exceeded".into(),
            SpecialistError::InvalidTransition => "invalid_transition".into(),
            other => format!("store: {other}"),
        })?;
        Ok(Value::Null)
    }
    fn snapshot(&self) -> Result<super::LogicalSnapshot, String> {
        projection::store_snapshot(&self.db)
    }
}
struct TaskOracle {
    pool: OraclePool,
    row: Value,
    outbox: Vec<Value>,
}
impl super::RelOracle for TaskOracle {
    type Op = TaskOp;
    fn apply(&mut self, op: &TaskOp) -> Result<Value, String> {
        let version = match *op {
            TaskOp::Claim { version, .. }
            | TaskOp::Transition { version }
            | TaskOp::MarkWait { version }
            | TaskOp::ReopenCapacity { version } => version,
        };
        let result = query(
            &self.pool,
            "mutateTask",
            json!({"expectedVersion":version.to_string(),"row":self.row}),
        )?;
        let Some(row) = result.get("ok") else {
            return Err("version_conflict".into());
        };
        if let TaskOp::Claim { capacity, .. } = *op {
            let assigned = query(
                &self.pool,
                "assignTask",
                json!({"owner":"owner","capacity":capacity.to_string(),"rows":[self.row]}),
            )?;
            if assigned.is_null() {
                return Err("capacity_exceeded".into());
            }
            self.row = row.clone();
            self.row["owner"] = json!("owner");
        } else {
            self.row = row.clone();
        }
        // The SQLite task triggers append a pending outbox event after each
        // successful version mutation; this is additional adapter evolution.
        self.outbox.push(json!({"kind":"pending","fields":{}}));
        Ok(Value::Null)
    }
    fn snapshot(&self) -> super::LogicalSnapshot {
        task_snapshot(&self.row, &self.outbox)
    }
}
fn append_task(root: &Path, oracle: &Path) -> Result<(), String> {
    use super::{RelOracle, StoreAdapter};
    let mut store = TaskStore::new()?;
    let mut model = TaskOracle {
        pool: OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
            .map_err(|e| format!("oracle: {e}"))?,
        row: json!({"version":"0","owner":"","active":true}),
        outbox: vec![json!({"kind":"pending","fields":{}})],
    };
    let mut steps = Vec::new();
    let ops = [
        TaskOp::Claim {
            version: 1,
            capacity: 1,
        },
        TaskOp::Claim {
            version: 0,
            capacity: 0,
        },
        TaskOp::Claim {
            version: 0,
            capacity: 1,
        },
        TaskOp::MarkWait { version: 1 },
        TaskOp::ReopenCapacity { version: 1 },
        TaskOp::ReopenCapacity { version: 2 },
        TaskOp::Transition { version: 0 },
        TaskOp::Transition { version: 3 },
    ];
    for op in ops {
        let before = store.snapshot()?;
        let full_before = snapshot(&store.db)?;
        let actual = store.apply(&op);
        let expected = model.apply(&op);
        if actual.is_err() && snapshot(&store.db)? != full_before {
            return Err("rejected task operation changed a specialist table".into());
        }
        let after = store.snapshot()?;
        let state = model.snapshot();
        if actual != expected || after != state || (actual.is_err() && before != after) {
            return Err(format!(
                "task replay mismatch: {actual:?} {expected:?} {after:?} {state:?}"
            ));
        }
        steps.push(super::transcript::Step {
            op,
            error: expected.err(),
            snapshot: state,
            divergence: None,
        });
    }
    let transcript = super::transcript::Transcript {
        seed: "task-1".into(),
        starting_fixture: Some("queued unowned task version 0".into()),
        steps,
    };
    let dir = root.join("testdata/formal/storediff");
    let file = dir.join("specialist.jsonl");
    let mut lines = std::fs::read_to_string(&file).map_err(|e| e.to_string())?;
    lines.push_str(&serde_json::to_string(&transcript).map_err(|e| e.to_string())?);
    lines.push('\n');
    let manifest = json!({"store":"specialist","sequences":5,"sha256":crate::manifest::sha256(lines.as_bytes()),"coverage":"task claim, reopen and transition; lease takeover, renewal, release; dispatch launch phases; outbox selection, begin, failure, fence, reconciliation and completion","incomplete":true});
    std::fs::write(file, lines).map_err(|e| e.to_string())?;
    std::fs::write(
        dir.join("specialist.manifest.json"),
        format!(
            "{}\n",
            crate::storediff::transcript::manifest_json(manifest).map_err(|e| e.to_string())?
        ),
    )
    .map_err(|e| e.to_string())?;
    Ok(())
}

#[cfg(test)]
mod ordering_tests {
    use super::super::CanonValue;
    use super::delivery_snapshot;

    #[test]
    fn delivery_snapshot_stores_sorted_status_text() {
        let status = serde_json::json!({"kind":"delivering","fields":{"z":2,"a":1}});
        let snapshot = delivery_snapshot(&status);
        assert_eq!(
            snapshot.tables["outbox"][0]["status"],
            CanonValue::Text(r#"{"fields":{"a":1,"z":2},"kind":"delivering"}"#.into())
        );
    }
}
