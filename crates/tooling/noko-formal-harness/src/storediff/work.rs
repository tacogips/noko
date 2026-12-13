//! Work-runtime oracle operations and transaction wire format.
//!
//! The explicit table and column inventory below records SQL data omitted from
//! the Lean projection. Schema drift is checked against the initialized store.
use noko_sqlitex::turso::params;
use std::{collections::BTreeMap, path::Path, time::Duration};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::{
    op::RelOracle,
    snapshot::{CanonValue, LogicalSnapshot},
};
use crate::{
    pool::OraclePool,
    protocol::{OracleReply, OracleRequest},
};

/// SQL tables with no Lean WorkState counterpart.
pub const DROPPED_TABLES: &[&str] = &[
    "work_intents",
    "work_pending_reservations",
    "work_evidence",
    "work_findings",
    "work_hosts",
    "work_handover_requests",
];

/// Columns dropped from each projected SQL table. Join keys and JSON payloads
/// used in projection are included in the separate retained-column inventory.
pub const DROPPED_COLUMNS: &[(&str, &[&str])] = &[
    ("work_tasks", &["intent_id", "version", "payload_json"]),
    (
        "work_attempts",
        &[
            "generation",
            "launch_token_digest",
            "authorized_at",
            "node_started_at",
            "superseded_by_fence",
        ],
    ),
    ("work_leases", &["credential_digest", "expires_at"]),
    (
        "work_cancellations",
        &["pending_handover", "cancellation_kind"],
    ),
    ("work_decisions", &["task_id", "session_id"]),
    ("work_decision_applications", &[]),
    ("work_handovers", &["digest"]),
];

#[cfg(test)]
const RETAINED_COLUMNS: &[(&str, &[&str])] = &[
    ("work_tasks", &["id", "state", "fence"]),
    (
        "work_attempts",
        &[
            "session_id",
            "attempt_id",
            "task_id",
            "state",
            "launch_phase",
            "payload_json",
        ],
    ),
    ("work_leases", &["session_id", "fence", "state"]),
    ("work_cancellations", &["session_id", "pending"]),
    ("work_decisions", &["id", "payload_json"]),
    (
        "work_decision_applications",
        &["decision_id", "payload_json"],
    ),
    (
        "work_handovers",
        &["id", "task_id", "session_id", "payload_json", "status"],
    ),
];

/// The arguments are bounded by i64 because logical SQL integers are i64.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Op {
    ReserveAttempt {
        task_id: u64,
        attempt_id: u64,
    },
    AuthorizeLaunch {
        id: u64,
    },
    RecoverPreLaunch {
        id: u64,
    },
    ReconcileAttempt {
        id: u64,
    },
    RequestCancellation {
        id: u64,
    },
    FenceOrphan {
        task_id: u64,
        attempt_id: u64,
    },
    SealHandover {
        task_id: u64,
        attempt_id: u64,
        handover_id: u64,
    },
    ApplyDecision {
        id: u64,
        decision: Value,
    },
    GrantTakeover {
        id: u64,
        successor: u64,
    },
}

impl Op {
    /// The catalog identifier represented by this operation.
    pub const fn catalog_id(&self) -> &'static str {
        match self {
            Self::ReserveAttempt { .. } => "work.request",
            Self::AuthorizeLaunch { .. } => "work.authorize_launch",
            Self::RecoverPreLaunch { .. } => "work.recover_pre_launch",
            Self::ReconcileAttempt { .. } => "work.reconcile",
            Self::RequestCancellation { .. } => "work.cancel",
            Self::FenceOrphan { .. } => "work.fence_orphan",
            Self::SealHandover { .. } => "work.seal_handover",
            Self::ApplyDecision { .. } => "work.apply_decision",
            Self::GrantTakeover { .. } => "work.reserve_takeover",
        }
    }

    fn request(&self, state: &Value) -> (&'static str, Value) {
        match self {
            Self::ReserveAttempt {
                task_id,
                attempt_id,
            } => (
                "reserveAttempt",
                json!({"s":state,"taskId":task_id.to_string(),"attemptId":attempt_id.to_string()}),
            ),
            Self::AuthorizeLaunch { id } => {
                ("authorizeLaunch", json!({"s":state,"id":id.to_string()}))
            }
            Self::RecoverPreLaunch { id } => {
                ("recoverPreLaunch", json!({"s":state,"id":id.to_string()}))
            }
            Self::ReconcileAttempt { id } => {
                ("reconcileAttempt", json!({"s":state,"id":id.to_string()}))
            }
            Self::RequestCancellation { id } => (
                "requestCancellation",
                json!({"s":state,"id":id.to_string()}),
            ),
            Self::FenceOrphan {
                task_id,
                attempt_id,
            } => (
                "fenceOrphan",
                json!({"s":state,"taskId":task_id.to_string(),"attemptId":attempt_id.to_string()}),
            ),
            Self::SealHandover {
                task_id,
                attempt_id,
                handover_id,
            } => (
                "sealHandover",
                json!({"s":state,"taskId":task_id.to_string(),"attemptId":attempt_id.to_string(),"handoverId":handover_id.to_string()}),
            ),
            Self::ApplyDecision { id, decision } => (
                "applyDecision",
                json!({"s":state,"id":id.to_string(),"d":decision}),
            ),
            Self::GrantTakeover { id, successor } => (
                "grantTakeover",
                json!({"s":state,"id":id.to_string(),"successor":successor.to_string()}),
            ),
        }
    }
}

/// Live Lean transaction client. Transport failures are distinguished from
/// modeled WorkError values with an `oracle:` prefix.
pub struct WorkOracle {
    pool: OraclePool,
    state: Value,
    next_id: u64,
}
impl WorkOracle {
    pub fn new(oracle: &Path, timeout: Duration) -> Result<Self, String> {
        let pool =
            OraclePool::new(oracle.to_path_buf(), vec![], 1, timeout).map_err(|e| e.to_string())?;
        Ok(Self {
            pool,
            state: json!({"tasks":[],"attempts":[],"leases":[],"cancellations":[],"appliedDecisions":[],"handovers":[]}),
            next_id: 0,
        })
    }

    /// Supply a projected WorkState encoded according to the Lean codec.
    pub fn with_state(mut self, state: Value) -> Self {
        self.state = state;
        self
    }
}
impl RelOracle for WorkOracle {
    type Op = Op;
    fn apply(&mut self, op: &Op) -> Result<Value, String> {
        let (function, args) = op.request(&self.state);
        let request = OracleRequest {
            id: self.next_id,
            module: "Runtime.WorkRuntime".into(),
            function: function.into(),
            args,
        };
        self.next_id = self.next_id.wrapping_add(1);
        let reply = self
            .pool
            .request(&request)
            .map_err(|e| format!("oracle: {e}"))?;
        let result = match reply {
            OracleReply::Ok { result, .. } => result,
            OracleReply::Err { error, .. } => return Err(format!("oracle: {error}")),
        };
        match result.get("kind").and_then(Value::as_str) {
            Some("error") => Err(result
                .pointer("/error/kind")
                .and_then(Value::as_str)
                .ok_or("oracle: malformed error")?
                .to_owned()),
            Some("ok") => {
                let pair = result
                    .get("value")
                    .and_then(Value::as_array)
                    .filter(|a| a.len() == 2)
                    .ok_or("oracle: malformed success")?;
                self.state = pair[0].clone();
                Ok(pair[1].clone())
            }
            _ => Err("oracle: malformed transaction result".into()),
        }
    }
    fn snapshot(&self) -> LogicalSnapshot {
        project_state(&self.state)
    }
}

/// Project the Lean wire state into sorted logical rows.
pub fn project_state(state: &Value) -> LogicalSnapshot {
    let mut tables = BTreeMap::new();
    for name in [
        "tasks",
        "attempts",
        "leases",
        "cancellations",
        "appliedDecisions",
        "handovers",
    ] {
        let mut rows = Vec::new();
        if let Some(entries) = state.get(name).and_then(Value::as_array) {
            for entry in entries {
                let Some(pair) = entry.as_array().filter(|pair| pair.len() == 2) else {
                    continue;
                };
                let mut row = BTreeMap::new();
                row.insert("id".into(), canonical_field("id", &pair[0]));
                if let Some(fields) = pair[1].as_object() {
                    for (key, value) in fields {
                        row.insert(key.clone(), canonical_field(key, value));
                    }
                }
                rows.push(row);
            }
        }
        tables.insert(name.into(), rows);
    }
    let mut snapshot = LogicalSnapshot { tables };
    snapshot.normalize();
    snapshot
}
fn canonical_field(name: &str, value: &Value) -> CanonValue {
    if value.is_null() {
        return CanonValue::Null;
    }
    if let Some(v) = value.as_bool() {
        return CanonValue::Int(i32::from(v).to_string());
    }
    if let Some(v) = value.as_str() {
        if [
            "id",
            "taskId",
            "attemptId",
            "decisionId",
            "handoverId",
            "fence",
            "payload",
            "createdAt",
            "successor",
        ]
        .contains(&name)
        {
            return CanonValue::Int(v.into());
        }
        return CanonValue::Text(v.into());
    }
    if let Some(kind) = value.get("kind").and_then(Value::as_str) {
        return CanonValue::Text(kind.into());
    }
    CanonValue::Text(crate::canon::canonical_json(value))
}

/// Generate the supported work sequences from the live Lean oracle.
pub fn generate(root: &Path, oracle: &Path) -> Result<(), String> {
    super::transcript::generate_work(root, oracle)
}

/// Map Rust errors to the Lean classes; backend and authorization failures have
/// no corresponding Lean constructor and remain explicitly unmodeled.
fn work_error_class(error: &noko_work::error::WorkStoreError) -> &'static str {
    use noko_work::error::WorkStoreError as E;
    match error {
        E::CancellationPending => "cancelled",
        E::LaunchTokenInvalid
        | E::InvalidAnswerSchema(_)
        | E::UnsupportedAnswerSchemaKeyword(_)
        | E::AnswerMustBeObject
        | E::AnswerSchemaRejected(_) => "invalid",
        E::VersionConflict
        | E::LiveAttemptExists
        | E::StaleInactivityObservation
        | E::UnansweredQuestions
        | E::CheckpointFailed
        | E::HandoverDigestMismatch => "conflict",
        E::Backend(_) | E::IncompatibleSchemaGeneration { .. } => "unmodeled",
    }
}

fn transition_error_class(error: &noko_work::workstore::TransitionError) -> &'static str {
    use noko_work::workstore::TransitionError as E;
    match error {
        E::NotFound => "missing",
        E::Conflict => "conflict",
        E::InvalidInput => "invalid",
        E::Unauthorized => "unmodeled",
        E::Store(error) => work_error_class(error),
    }
}

#[path = "work_ids.rs"]
mod work_ids;
use work_ids::IdMaps;

/// A disposable SQLite fixture with one reserved work attempt.
pub struct WorkStore {
    _root: tempfile::TempDir,
    store: noko_store_sqlite::session::SqliteStore,
    ids: std::cell::RefCell<IdMaps>,
}
impl WorkStore {
    pub fn new() -> Result<Self, String> {
        let root = tempfile::tempdir().map_err(|e| e.to_string())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
                .map_err(|e| e.to_string())?;
        }
        let root_path = root.path().canonicalize().map_err(|e| e.to_string())?;
        let db = noko_store_sqlite::schema::open(&root_path).map_err(|e| e.to_string())?;
        let store = noko_store_sqlite::session::SqliteStore::from_database(db);
        let now = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
            .map_err(|e| e.to_string())?
            .to_utc();
        let mut task = noko_work::task::Task::new(
            noko_work::ids::TaskId::new("1").map_err(|e| e.to_string())?,
            noko_work::ids::IntentId::new("intent").map_err(|e| e.to_string())?,
            "title".into(),
            "instruction".into(),
        );
        task.state = noko_work::enums::TaskState::Running;
        task.fence = 1;
        let attempt = noko_work::attempt::Attempt {
            id: noko_work::ids::AttemptId::new("2").map_err(|e| e.to_string())?,
            task_id: task.id.clone(),
            generation: 1,
            session_id: "2".into(),
            entry: noko_work::attempt::AttemptEntry::Start,
            lineage: None,
            isolation: None,
            state: noko_work::enums::AttemptState::Prepared,
            outcome: None,
            launch: Some(noko_work::attempt::AttemptLaunchMetadata {
                phase: noko_work::enums::LaunchPhase::Reserved,
                token_digest: noko_work::workstore::lease::credential_digest(b"launch"),
                reserved_at: now,
                authorized_at: None,
                node_started_at: None,
                updated_at: now,
            }),
            judged_attempt_id: None,
            takeover_lineage: None,
            superseded_by_fence: None,
        };
        let task_json = serde_json::to_string(&task).map_err(|e| e.to_string())?;
        let attempt_json = serde_json::to_string(&attempt).map_err(|e| e.to_string())?;
        let session_id = noko_session::model::SessionId::new("2").map_err(|e| e.to_string())?;
        let snapshot = noko_session::model::SessionSnapshot {
            session_id: session_id.clone(),
            root_session_id: session_id,
            parent_session_id: None,
            workflow_id: noko_workflow::model::WorkflowId::new("workflow")
                .map_err(|e| e.to_string())?,
            status: noko_session::model::SessionStatus::Running,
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
        store.immediate_transaction(|tx| {
            noko_work::workstore::schema::initialize(tx, &root_path.join("runtime-message-log.sqlite"))
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            tx.connection().execute_batch(
                "INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}');\
                 INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES ('1','intent',1,1,'running','{}');\
                 INSERT INTO work_attempts(session_id,attempt_id,task_id,state,launch_phase,launch_token_digest) VALUES ('2','2','1','prepared','reserved','abfc412ce6e530df63b0dc9bf4e02bb3cb1719ab967c8f4ea3951ab5bae4ff3f');\
                 INSERT INTO work_leases(session_id,fence,state,expires_at) VALUES ('2',1,'active','2026-01-01T00:05:00.000Z');\
                 UPDATE work_attempts SET generation=1,payload_json='{\"launch\":{}}' WHERE session_id='2';\
                 INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES ('evidence-placement-2','1','2','{\"kind\":\"placement\",\"hostId\":\"host\"}');"
            ).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            tx.connection().execute("UPDATE work_tasks SET payload_json=?1 WHERE id='1'", params![&task_json]).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            tx.connection().execute("UPDATE work_attempts SET payload_json=?1 WHERE session_id='2'", params![&attempt_json]).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            noko_store_sqlite::session::save(tx, &snapshot)?;
            Ok(())
        }).map_err(|e| e.to_string())?;
        Ok(Self {
            _root: root,
            store,
            ids: std::cell::RefCell::new(IdMaps::default()),
        })
    }
    /// Construct a named starting fixture for deterministic transcript replay.
    pub fn from_fixture(fixture: Option<&str>) -> Result<Self, String> {
        use super::op::StoreAdapter;
        match fixture {
            None => Self::new(),
            Some("ready") => Self::new_ready(),
            Some("needs_decision") => Self::new_needs_decision(),
            Some("authorized") | Some("sealed") => {
                let mut store = Self::new_workflow()?;
                store.apply(&Op::AuthorizeLaunch { id: 2 })?;
                if fixture == Some("sealed") {
                    store.apply(&Op::SealHandover {
                        task_id: 1,
                        attempt_id: 2,
                        handover_id: 3,
                    })?;
                }
                Ok(store)
            }
            Some(other) => Err(format!("unknown work fixture {other}")),
        }
    }

    /// The initial fixture in the Lean codec.
    pub fn initial_state() -> Value {
        json!({"tasks":[["1",{"state":{"kind":"running","fields":{}},"fence":"1"}]],
            "attempts":[["2",{"taskId":"1","state":{"kind":"prepared","fields":{}},"phase":{"kind":"reserved","fields":{}}}]],
            "leases":[["2",{"fence":"1","state":{"kind":"active","fields":{}}}]],
            "cancellations":[],"appliedDecisions":[],"handovers":[]})
    }

    /// A reserved attempt whose task has a workflow plan for takeover.
    pub fn new_workflow() -> Result<Self, String> {
        let store = Self::new()?;
        store.store.immediate_transaction(|tx| {
            tx.connection().execute(
                "UPDATE work_tasks SET payload_json=json_set(payload_json,'$.plan',json(?1)) WHERE id='1'",
                params![r#"{"kind":"workflow","workflow":{"name":"workflow"}}"#],
            ).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            Ok(())
        }).map_err(|e| e.to_string())?;
        Ok(store)
    }

    /// A ready task with no attempt or lease, suitable for reservation.
    pub fn new_ready() -> Result<Self, String> {
        let store = Self::new()?;
        store.store.immediate_transaction(|tx| {
            tx.connection().execute_batch(r#"DELETE FROM work_leases; DELETE FROM work_attempts; UPDATE work_tasks SET state='ready',fence=0,payload_json=json_set(payload_json,'$.state','ready','$.fence',0,'$.plan',json('{"kind":"workflow","workflow":{"name":"workflow"}}'));"#)
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            Ok(())
        }).map_err(|e| e.to_string())?;
        Ok(store)
    }

    /// Lean state corresponding to `new_ready`.
    pub fn ready_state() -> Value {
        json!({"tasks":[["1",{"state":{"kind":"ready","fields":{}},"fence":"0"}]],"attempts":[],"leases":[],"cancellations":[],"appliedDecisions":[],"handovers":[]})
    }

    /// A reconciled attempt whose task awaits a human decision.
    pub fn new_needs_decision() -> Result<Self, String> {
        let store = Self::new()?;
        store.store.immediate_transaction(|tx| {
            tx.connection().execute_batch("DELETE FROM work_leases; UPDATE work_tasks SET state='needsDecision',version=3,fence=2,payload_json=json_set(payload_json,'$.state','needsDecision','$.version',3,'$.fence',2); UPDATE work_attempts SET state='reconciled',launch_phase='terminal',superseded_by_fence=2,payload_json=json_set(payload_json,'$.state','reconciled','$.launch.phase','terminal','$.supersededByFence',2);")
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            Ok(())
        }).map_err(|e| e.to_string())?;
        Ok(store)
    }

    /// Lean state corresponding to `new_needs_decision`.
    pub fn needs_decision_state() -> Value {
        json!({"tasks":[["1",{"state":{"kind":"needsDecision","fields":{}},"fence":"2"}]],"attempts":[["2",{"taskId":"1","state":{"kind":"reconciled","fields":{}},"phase":{"kind":"terminal","fields":{}}}]],"leases":[],"cancellations":[],"appliedDecisions":[],"handovers":[]})
    }

    /// Project the durable fixture as a Lean wire state for a live comparison.
    pub fn wire_state(&self) -> Result<Value, String> {
        self.store
            .transaction(|tx| {
                let mut state = super::snapshot::work_tables(tx)
                    .map_err(noko_session::store::StoreError::Backend)?;
                self.ids.borrow_mut().project(&mut state);
                Ok(state)
            })
            .map_err(|error| error.to_string())
    }
}

impl super::op::StoreAdapter for WorkStore {
    type Op = Op;
    fn apply(&mut self, op: &Op) -> Result<Value, String> {
        use noko_work::workstore::{cancel, launch, orphan, report, start, takeover};
        let ids = self.ids.borrow();
        let mut class = None;
        let result = self.store.immediate_transaction(|tx| {
            let outcome = match op {
                Op::ReserveAttempt {
                    task_id,
                    attempt_id,
                } => {
                    let backend = |e: String| noko_session::store::StoreError::Backend(e);
                    let now = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
                        .map_err(|e| backend(e.to_string()))?
                        .to_utc();
                    let task = noko_work::ids::TaskId::new(ids.tasks.resolve(*task_id))
                        .map_err(|e| backend(e.to_string()))?;
                    let attempt = noko_work::ids::AttemptId::new(ids.attempts.resolve(*attempt_id))
                        .map_err(|e| backend(e.to_string()))?;
                    let decision =
                        noko_work::ids::DecisionId::new(format!("decision-{}", ids.attempts.resolve(*attempt_id)))
                            .map_err(|e| backend(e.to_string()))?;
                    let session = noko_session::model::SessionId::new(ids.attempts.resolve(*attempt_id))
                        .map_err(|e| backend(e.to_string()))?;
                    let snapshot = noko_session::model::SessionSnapshot {
                        session_id: session.clone(),
                        root_session_id: session,
                        parent_session_id: None,
                        workflow_id: noko_workflow::model::WorkflowId::new("workflow")
                            .map_err(|e| backend(e.to_string()))?,
                        status: noko_session::model::SessionStatus::Created,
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
                    let host = noko_work::placement::resolver::Host {
                        host_id: "host".into(),
                        observed_at_ms: now.timestamp_millis(),
                        capacity: Some(1),
                        traits: Default::default(),
                        plugins: Default::default(),
                        backends: Default::default(),
                    };
                    let requirement = noko_work::placement::resolver::Requirement {
                        id: "fixture".into(),
                        required_traits: Default::default(),
                        plugin: None,
                        backend: None,
                    };
                    let workflow = json!({"workflow":{"id":"workflow"},"payloads":{}});
                    let result = start::reserve_and_admit(
                        tx,
                        start::StartInput {
                            task_id: &task,
                            expected_version: 1,
                            attempt_id: &attempt,
                            decision_id: &decision,
                            snapshot: &snapshot,
                            workflow_evidence: &workflow,
                            owner: "fixture",
                            local_host: &host,
                            workers: &[],
                            requirements: &[requirement],
                            placement_maximum_age_ms: 60_000,
                            claim_generation: "fixture",
                            launch_token: b"0123456789abcdef0123456789abcdef",
                            lease_credential: b"0123456789abcdef0123456789abcdef",
                            now,
                        },
                    );
                    return result.map(|_| ()).map_err(|error| {
                        if !matches!(&error, noko_work::workstore::TransitionError::Store(noko_work::error::WorkStoreError::Backend(message)) if message != "cancellation pending") && !matches!(&error, noko_work::workstore::TransitionError::Store(noko_work::error::WorkStoreError::IncompatibleSchemaGeneration { .. })) { class = Some(transition_error_class(&error).to_owned()); }
                        backend(error.to_string())
                    });
                }
                Op::AuthorizeLaunch { id } => {
                    let attempt = ids.attempts.resolve(*id);
                    let session = super::snapshot::attempt_session(tx, &attempt)?;
                    launch::authorize_launch_issuing_lease_credential(
                        tx, &session, b"launch", b"report",
                        chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
                            .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?.to_utc(),
                    )
                }
                Op::RecoverPreLaunch { id } => {
                    let attempt = ids.attempts.resolve(*id);
                    let session = super::snapshot::attempt_session(tx, &attempt)?;
                    // The operation has no task argument; use a nonexistent ID
                    // when no association exists and let the workstore classify it.
                    let task: String = tx.connection().query_row("SELECT COALESCE((SELECT task_id FROM work_attempts WHERE attempt_id=?1),'missing-task')", params![&attempt], |row| row.get(0)).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
                    let digest = noko_work::workstore::lease::credential_digest(b"launch");
                    launch::recover_pre_launch(
                        tx,
                        launch::RecoverPreLaunch {
                            host_id: "host",
                            task_id: &task,
                            attempt_id: &attempt,
                            session_id: &session,
                            expected_version: 1,
                            expected_fence: 1,
                            expected_token_digest: &digest,
                            replacement_token: b"0123456789abcdef0123456789abcdef",
                            now: chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
                                .map_err(|e| {
                                    noko_session::store::StoreError::Backend(e.to_string())
                                })?
                                .to_utc(),
                        },
                    )
                }
                Op::ReconcileAttempt { id } => {
                    let backend = |e: String| noko_session::store::StoreError::Backend(e);
                    let attempt = noko_work::ids::AttemptId::new(ids.attempts.resolve(*id))
                        .map_err(|e| backend(e.to_string()))?;
                    let session_id = noko_session::model::SessionId::new(super::snapshot::attempt_session(tx, attempt.as_str())?)
                        .map_err(|e| backend(e.to_string()))?;
                    let now = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
                        .map_err(|e| backend(e.to_string()))?.to_utc();
                    let mut snapshot = super::snapshot::session_or_sentinel(tx, &session_id, now)?;
                    snapshot.status = noko_session::model::SessionStatus::Completed;
                    let result = report::reconcile(
                        tx,
                        report::ReportInput {
                            attempt_id: &attempt,
                            fence: 1,
                            lease_credential: b"report",
                            snapshot: &snapshot,
                            deliverables: &[],
                            handover: None,
                            now,
                        },
                    );
                    return result.map(|_| ()).map_err(|error| {
                        if !matches!(&error, noko_work::workstore::TransitionError::Store(noko_work::error::WorkStoreError::Backend(message)) if message != "cancellation pending") && !matches!(&error, noko_work::workstore::TransitionError::Store(noko_work::error::WorkStoreError::IncompatibleSchemaGeneration { .. })) { class = Some(transition_error_class(&error).to_owned()); }
                        backend(error.to_string())
                    });
                }
                Op::SealHandover { task_id, attempt_id, handover_id } => {
                    let result = super::snapshot::seal_work_handover(tx, &ids.tasks.resolve(*task_id), &ids.attempts.resolve(*attempt_id), &ids.handovers.resolve(*handover_id));
                    return result.map(|_| ()).map_err(|error| {
                        if !matches!(&error, noko_work::workstore::TransitionError::Store(noko_work::error::WorkStoreError::Backend(message)) if message != "cancellation pending") && !matches!(&error, noko_work::workstore::TransitionError::Store(noko_work::error::WorkStoreError::IncompatibleSchemaGeneration { .. })) { class = Some(transition_error_class(&error).to_owned()); }
                        noko_session::store::StoreError::Backend(error.to_string())
                    });
                }
                Op::ApplyDecision { id, decision } => {
                    let mut decision = decision.clone();
                    if let Some(id) = decision.get("taskId").and_then(Value::as_str).and_then(|id| id.parse::<u64>().ok()) {
                        decision["taskId"] = json!(ids.tasks.resolve(id));
                    }
                    let result = super::snapshot::apply_work_decision(tx, &ids.decisions.resolve(*id), &decision);
                    return result.map(|_| ()).map_err(|error| {
                        if !matches!(&error, noko_work::workstore::TransitionError::Store(noko_work::error::WorkStoreError::Backend(message)) if message != "cancellation pending") && !matches!(&error, noko_work::workstore::TransitionError::Store(noko_work::error::WorkStoreError::IncompatibleSchemaGeneration { .. })) { class = Some(transition_error_class(&error).to_owned()); }
                        noko_session::store::StoreError::Backend(error.to_string())
                    });
                }
                Op::GrantTakeover { id, successor } => {
                    let input_error = |e: String| noko_session::store::StoreError::Backend(e);
                    // The operation has no task argument. Use a nonexistent ID
                    // for a missing association and let the workstore classify it.
                    let task_id: String = tx.connection().query_row(
                        "SELECT COALESCE((SELECT task_id FROM work_handovers WHERE id=?1), 'missing-task')",
                        params![ids.handovers.resolve(*id)], |row| row.get(0),
                    ).map_err(|e| input_error(e.to_string()))?;
                    let task = noko_work::ids::TaskId::new(task_id).map_err(|e| input_error(e.to_string()))?;
                    let handover = noko_work::ids::HandoverId::new(ids.handovers.resolve(*id))
                        .map_err(|e| input_error(e.to_string()))?;
                    let attempt = noko_work::ids::AttemptId::new(ids.attempts.resolve(*successor))
                        .map_err(|e| input_error(e.to_string()))?;
                    let decision = noko_work::ids::DecisionId::new(format!("decision-takeover-{}", ids.attempts.resolve(*successor)))
                        .map_err(|e| input_error(e.to_string()))?;
                    let session = ids.attempts.resolve(*successor);
                    let now = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
                        .map_err(|e| input_error(e.to_string()))?
                        .to_utc();
                    let result = takeover::reserve(
                        tx,
                        takeover::TakeoverInput {
                            task_id: &task,
                            handover_id: &handover,
                            attempt_id: &attempt,
                            session_id: &session,
                            decision_id: &decision,
                            host_id: "host",
                            traits: &[],
                            backend: None,
                            model: None,
                            lease_credential: b"0123456789abcdef0123456789abcdef",
                            now,
                        },
                    );
                    return result.map(|_| ()).map_err(|error| {
                        if !matches!(&error, noko_work::workstore::TransitionError::Store(noko_work::error::WorkStoreError::Backend(message)) if message != "cancellation pending") && !matches!(&error, noko_work::workstore::TransitionError::Store(noko_work::error::WorkStoreError::IncompatibleSchemaGeneration { .. })) { class = Some(transition_error_class(&error).to_owned()); }
                        input_error(error.to_string())
                    });
                }
                Op::FenceOrphan {
                    task_id,
                    attempt_id,
                } => {
                    let _ = task_id;
                    let attempt = ids.attempts.resolve(*attempt_id);
                    let now = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:10:00Z")
                        .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?
                        .to_utc();
                    let session = super::snapshot::attempt_session(tx, &attempt)?;
                    orphan::fence_orphan(tx, &session, now).map(|_| ())
                }
                Op::RequestCancellation { id } => {
                    let attempt = ids.attempts.resolve(*id);
                    let session = super::snapshot::attempt_session(tx, &attempt)?;
                    cancel::request(tx, &session, cancel::CancellationKind::Cancel)
                }
            };
            outcome.map_err(|error| {
                if !matches!(&error, noko_work::error::WorkStoreError::Backend(message) if message != "attempt not found" && message != "live leased attempt not found" && message != "cancellation pending") && !matches!(&error, noko_work::error::WorkStoreError::IncompatibleSchemaGeneration { .. }) { class = Some(work_error_class(&error).to_owned()); }
                noko_session::store::StoreError::Backend(error.to_string())
            })
        });
        result
            .map(|()| Value::Null)
            .map_err(|error| class.unwrap_or_else(|| format!("store: {error}")))
    }
    fn snapshot(&self) -> Result<LogicalSnapshot, String> {
        let result = self.store.transaction(|tx| {
            let backend = |e: String| noko_session::store::StoreError::Backend(e);
            let mut state = super::snapshot::work_tables(tx).map_err(backend)?;
            self.ids.borrow_mut().project(&mut state);
            Ok(project_state(&state))
        });
        result.map_err(|error| error.to_string())
    }
}

#[cfg(test)]
#[path = "work_tests.rs"]
mod adapter_inventory_tests;
