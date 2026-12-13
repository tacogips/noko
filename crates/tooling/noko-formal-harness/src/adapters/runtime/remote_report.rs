use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_sqlitex::turso::params;
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Runtime.RemoteReport",
        function: "reconcile",
        kind: AdapterKind::Relational {
            call: report,
            relation: equal,
            why: "The SQLite receipt and durable lease are projected to the abstract reconciliation state.",
        },
    },
    AdapterEntry {
        module: "Runtime.RemoteReport",
        function: "runtimeCallbacksAllowed",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "reconcile",
        }),
    },
    AdapterEntry {
        module: "Runtime.RemoteReport",
        function: "suspendedReconciliationAllowed",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "reconcile",
        }),
    },
    AdapterEntry {
        module: "Runtime.RemoteReport",
        function: "reconcileExpiredOwner",
        kind: AdapterKind::Relational {
            call: owner,
            relation: equal,
            why: "SQLite commits or rolls back the owner-loss fence while the model projects pending state and the resulting fence.",
        },
    },
    AdapterEntry {
        module: "Runtime.RemoteReport",
        function: "deliverAtGate",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "reconcileExpiredOwner",
        }),
    },
    AdapterEntry {
        module: "Runtime.RemoteReport",
        function: "fenceAtGate",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "reconcileExpiredOwner",
        }),
    },
    AdapterEntry {
        module: "Runtime.RemoteReport",
        function: "matchesLive",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "reconcile",
        }),
    },
    AdapterEntry {
        module: "Runtime.RemoteReport",
        function: "HandoverLock.rank",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "reconcileExpiredOwner",
        }),
    },
];

fn equal(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn fail(e: impl std::fmt::Display) -> AdapterError {
    AdapterError::Rust(e.to_string())
}
fn owner(v: &Value) -> Result<Value, AdapterError> {
    use noko_session::{SessionId, SessionSnapshot, SessionStatus};
    use noko_store_sqlite::{SqliteStore, schema, session};
    use noko_work::{
        attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
        enums::{AttemptState, LaunchPhase, TaskState},
        error::WorkStoreError,
        ids::{AttemptId, IntentId, TaskId},
        task::Task,
        workstore::{orphan, request, schema as work_schema},
    };
    use noko_workflow::model::WorkflowId;
    let pending = v
        .get("pending")
        .ok_or_else(|| AdapterError::Decode("pending".into()))?;
    let binding = pending
        .get("binding")
        .ok_or_else(|| AdapterError::Decode("binding".into()))?;
    let expected = v
        .get("expected")
        .ok_or_else(|| AdapterError::Decode("expected".into()))?;
    let get_str = |value: &Value, key: &str| -> Result<String, AdapterError> {
        value
            .get(key)
            .and_then(Value::as_str)
            .map(str::to_owned)
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let get_num = |value: &Value, key: &str| -> Result<u64, AdapterError> {
        crate::canon::decode_u64(
            value
                .get(key)
                .ok_or_else(|| AdapterError::Decode(key.into()))?,
        )
        .map_err(|e| AdapterError::Decode(e.to_string()))
    };
    let expires = get_num(pending, "expiresAt")?;
    let now = get_num(v, "now")?;
    let fence = get_num(binding, "fence")?;
    if expires > 1_000_000 || now > 1_000_000 || fence > 1_000_000 {
        return Err(AdapterError::Domain("bounded fixture".into()));
    }
    let flag = |value: &Value, key: &str| {
        value
            .get(key)
            .and_then(Value::as_bool)
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let authorized = flag(v, "authorized")?;
    let durable = flag(v, "durableCommit")?;
    let is_pending = flag(pending, "immediateHandoverPending")?;
    let request_name = get_str(binding, "request")?;
    let mapped = |key: &str| -> &str {
        if expected.get(key) == binding.get(key) {
            match key {
                "task" => "task",
                "attempt" => "attempt",
                "session" => "session",
                "host" => "host",
                "request" => "request",
                _ => "",
            }
        } else {
            "wrong"
        }
    };
    let dir = tempfile::TempDir::new().map_err(fail)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(fail)?;
    }
    let store = SqliteStore::from_database(
        schema::open(&dir.path().canonicalize().map_err(fail)?).map_err(fail)?,
    );
    let before = chrono::DateTime::from_timestamp(0, 0)
        .ok_or_else(|| AdapterError::Domain("time".into()))?;
    let expiry = chrono::DateTime::from_timestamp(expires as i64, 0)
        .ok_or_else(|| AdapterError::Domain("time".into()))?;
    let time = chrono::DateTime::from_timestamp(now as i64, 0)
        .ok_or_else(|| AdapterError::Domain("time".into()))?;
    let mut task = Task::new(
        TaskId::new("task").map_err(fail)?,
        IntentId::new("intent").map_err(fail)?,
        "title".into(),
        "instruction".into(),
    );
    task.state = TaskState::Running;
    task.fence = fence;
    let attempt = Attempt {
        id: AttemptId::new("attempt").map_err(fail)?,
        task_id: task.id.clone(),
        generation: 1,
        session_id: "session".into(),
        entry: AttemptEntry::Start,
        lineage: None,
        isolation: None,
        state: AttemptState::Running,
        outcome: None,
        launch: Some(AttemptLaunchMetadata {
            phase: LaunchPhase::NodeStarted,
            token_digest: "".into(),
            reserved_at: before,
            authorized_at: Some(before),
            node_started_at: Some(before),
            updated_at: before,
        }),
        judged_attempt_id: None,
        takeover_lineage: None,
        superseded_by_fence: None,
    };
    let id = SessionId::new("session").map_err(fail)?;
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").map_err(fail)?,
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: before,
        updated_at: before,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let result = store.immediate_transaction(|tx| {
        let backend = |e: String| noko_session::StoreError::Backend(e);
        work_schema::initialize(tx, &dir.path().join("runtime-message-log.sqlite")).map_err(|e| backend(e.to_string()))?;
        session::save(tx, &snapshot)?;
        let conn = tx.connection();
        conn.execute("INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}')", []).map_err(|e| backend(e.to_string()))?;
        conn.execute("INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES ('task','intent',1,?1,'running',?2)", params![fence.to_string(), serde_json::to_string(&task).map_err(|e| backend(e.to_string()))?]).map_err(|e| backend(e.to_string()))?;
        conn.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,launch_phase,payload_json) VALUES ('session','attempt','task','running','nodeStarted',?1)", params![serde_json::to_string(&attempt).map_err(|e| backend(e.to_string()))?]).map_err(|e| backend(e.to_string()))?;
        conn.execute("INSERT INTO work_leases(session_id,fence,state,expires_at) VALUES ('session',?1,'active',?2)", params![fence.to_string(), expiry.to_rfc3339()]).map_err(|e| backend(e.to_string()))?;
        conn.execute("INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES ('evidence-placement-attempt','task','session',?1)", params![json!({"kind":"placement","hostId":"host"}).to_string()]).map_err(|e| backend(e.to_string()))?;
        request::request(tx, request::RequestInput { request_id:"request", task_id:"task", reason:"handover", immediate:true, target:None, sinks:&[], requested_at:before }).map_err(|e| backend(e.to_string()))?;
        if !is_pending { conn.execute("UPDATE work_cancellations SET pending=0 WHERE session_id='session'", []).map_err(|e| backend(e.to_string()))?; }
        if !durable { conn.execute_batch("CREATE TEMP TRIGGER reject_owner_loss BEFORE INSERT ON work_evidence WHEN NEW.id='evidence-attempt-owner-loss' BEGIN SELECT RAISE(ABORT, 'reject'); END;").map_err(|e| backend(e.to_string()))?; }
        let original = crate::storediff::snapshot::work_tables(tx).map_err(backend)?;
        // Authentication is the caller's responsibility; only admitted calls reach the store.
        let result = if authorized {
            let expected_fence = get_num(expected, "fence").map_err(|e| backend(e.to_string()))?;
            match orphan::reconcile_expired_owner(tx, orphan::ReconcileExpiredOwner { request_id: mapped("request"), task_id: mapped("task"), attempt_id: mapped("attempt"), session_id: mapped("session"), host_id: mapped("host"), fence: expected_fence, now:time }) {
                Ok(next) => Some(next),
                Err(WorkStoreError::Backend(message)) if
                    ((!is_pending || ["request", "task", "attempt", "session"].iter().any(|key| mapped(key) == "wrong") || expected_fence != fence) && message == "pending handover owner not found")
                    || (is_pending && ["request", "task", "attempt", "session"].iter().all(|key| mapped(key) != "wrong") && expected_fence == fence && mapped("host") == "wrong" && message == "placement mismatch")
                    || (is_pending && ["request", "task", "attempt", "session", "host"].iter().all(|key| mapped(key) != "wrong") && expected_fence == fence && expires >= now && message == "lease has not expired")
                    || (is_pending && ["request", "task", "attempt", "session", "host"].iter().all(|key| mapped(key) != "wrong") && expected_fence == fence && expires < now && !durable && (message == "reject" || message.ends_with(": reject"))) => None,
                Err(error) => return Err(backend(error.to_string())),
            }
        } else { None };
        let after = crate::storediff::snapshot::work_tables(tx).map_err(backend)?;
        if result.is_none() && after != original { return Err(backend("owner loss failure changed work tables".into())); }
        Ok(result)
    }).map_err(fail)?;
    Ok(match result {
        Some(next) => {
            json!({"kind":"fenced", "fields":{"request":request_name, "newFence":next.to_string()}})
        }
        None => json!({"kind":"denied", "fields":{"pending":pending}}),
    })
}

fn report(v: &Value) -> Result<Value, AdapterError> {
    use noko_session::{SessionId, SessionSnapshot, SessionStatus};
    use noko_store_sqlite::{SqliteStore, schema};
    use noko_work::{
        attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
        enums::{AttemptState, LaunchPhase, TaskState},
        ids::{AttemptId, IntentId, TaskId},
        model::{TaskPlan, WorkflowReference},
        task::Task,
        workstore::{
            TransitionError, lease,
            report::{self, ReportInput},
            schema as work_schema,
        },
    };
    use noko_workflow::model::WorkflowId;
    let state = v
        .get("state")
        .ok_or_else(|| AdapterError::Decode("state".into()))?;
    let input = v
        .get("report")
        .ok_or_else(|| AdapterError::Decode("report".into()))?;
    let receipt = state
        .get("receipt")
        .ok_or_else(|| AdapterError::Decode("receipt".into()))?;
    let live = state
        .get("liveLease")
        .ok_or_else(|| AdapterError::Decode("liveLease".into()))?;
    let lease_value = if receipt.is_null() {
        live
    } else {
        &receipt["lease"]
    };
    if lease_value.is_null() {
        return Err(AdapterError::Domain("a lease fixture is required".into()));
    }
    let string = |x: &Value, key: &str| {
        x.get(key)
            .and_then(Value::as_str)
            .map(str::to_owned)
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let number = |x: &Value, key: &str| {
        crate::canon::decode_u64(x.get(key).ok_or_else(|| AdapterError::Decode(key.into()))?)
            .map_err(|e| AdapterError::Decode(e.to_string()))
    };
    let original_fence = number(lease_value, "fence")?;
    let fence = number(input, "fence")?;
    let expiry = number(lease_value, "expiresAt")?;
    let now = number(input, "now")?;
    if original_fence > 1000000
        || fence > 1000000
        || expiry == 0
        || expiry > 1000000
        || now > 1000000
    {
        return Err(AdapterError::Domain("bounded lease".into()));
    }
    let token = string(lease_value, "digest")?;
    let input_token = string(input, "digest")?;
    if token.is_empty() || input_token.is_empty() {
        return Err(AdapterError::Domain("nonempty credential".into()));
    }
    let payload = string(input, "payload")?;
    let valid = v
        .get("validDisposition")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("validDisposition".into()))?;
    let old_writes = number(state, "reconciliationWrites")?;
    let dir = tempfile::TempDir::new().map_err(fail)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(fail)?;
    }
    let root = dir.path().canonicalize().map_err(fail)?;
    let store = SqliteStore::from_database(schema::open(&root).map_err(fail)?);
    let time = |n: u64| {
        chrono::DateTime::from_timestamp(n as i64, 0)
            .ok_or_else(|| AdapterError::Domain("time".into()))
    };
    let start = time(0)?;
    let exp = time(expiry)?;
    let at = time(now)?;
    let mut task = Task::new(
        TaskId::new("task").map_err(fail)?,
        IntentId::new("intent").map_err(fail)?,
        "title".into(),
        "instruction".into(),
    );
    task.state = TaskState::Running;
    task.fence = original_fence;
    task.plan = Some(TaskPlan::Workflow {
        workflow: WorkflowReference {
            name: "workflow".into(),
            scope: None,
            workflow_definition_dir: None,
        },
    });
    let attempt_id = AttemptId::new("attempt").map_err(fail)?;
    let attempt = Attempt {
        id: attempt_id.clone(),
        task_id: task.id.clone(),
        generation: 1,
        session_id: "session".into(),
        entry: AttemptEntry::Start,
        lineage: None,
        isolation: None,
        state: AttemptState::Prepared,
        outcome: None,
        launch: Some(AttemptLaunchMetadata {
            phase: LaunchPhase::Authorized,
            token_digest: String::new(),
            reserved_at: start,
            authorized_at: Some(start),
            node_started_at: None,
            updated_at: start,
        }),
        judged_attempt_id: None,
        takeover_lineage: None,
        superseded_by_fence: None,
    };
    let id = SessionId::new("session").map_err(fail)?;
    let snapshot = |payload: &str, valid: bool| -> Result<SessionSnapshot, AdapterError> {
        Ok(SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id.clone(),
            parent_session_id: None,
            workflow_id: WorkflowId::new(if valid { "workflow" } else { "other" }).map_err(fail)?,
            status: SessionStatus::Completed,
            failure_kind: None,
            current_step_id: None,
            created_at: start,
            updated_at: start,
            executions: vec![],
            messages: vec![],
            variables: json!({"payload":payload}),
            recovery_lineage: None,
            metadata: json!({}),
        })
    };
    let reported = snapshot(&payload, valid || !receipt.is_null())?;
    let initial = if receipt.is_null() {
        None
    } else {
        Some(snapshot(&string(receipt, "payload")?, true)?)
    };
    let result = store.immediate_transaction(|tx| {
        let backend=|e: String| noko_session::StoreError::Backend(e);
        work_schema::initialize(tx,&root.join("runtime-message-log.sqlite")).map_err(|e|backend(e.to_string()))?;
        let c=tx.connection();
        c.execute("INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}')",[]).map_err(|e|backend(e.to_string()))?;
        c.execute("INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES ('task','intent',1,?1,'running',?2)",params![original_fence.to_string(),serde_json::to_string(&task).map_err(|e|backend(e.to_string()))?]).map_err(|e|backend(e.to_string()))?;
        c.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,payload_json) VALUES ('session','attempt','task','prepared',1,'authorized',?1)",params![serde_json::to_string(&attempt).map_err(|e|backend(e.to_string()))?]).map_err(|e|backend(e.to_string()))?;
        c.execute("INSERT INTO work_leases(session_id,fence,state,credential_digest,expires_at) VALUES ('session',?1,'active',?2,?3)",params![original_fence.to_string(),lease::credential_digest(token.as_bytes()),exp.to_rfc3339()]).map_err(|e|backend(e.to_string()))?;
        fn make<'a>(attempt_id: &'a AttemptId, snapshot: &'a SessionSnapshot, fence: u64, credential: &'a [u8], now: chrono::DateTime<chrono::Utc>) -> ReportInput<'a> { ReportInput { attempt_id, fence, lease_credential:credential, snapshot, deliverables:&[], handover:None, now } }
        if let Some(initial)=initial.as_ref() { report::reconcile(tx,make(&attempt_id,initial,original_fence,token.as_bytes(),start)).map_err(|e|backend(format!("seed report: {e}")))?; }
        let before=crate::storediff::snapshot::work_tables(tx).map_err(backend)?;
        let outcome=match report::reconcile(tx,make(&attempt_id,&reported,fence,input_token.as_bytes(),at)) { Ok(_) if initial.is_some()=>"replayed", Ok(_)=>"committed", Err(TransitionError::Unauthorized)=>"unauthorized", Err(TransitionError::Conflict|TransitionError::InvalidInput)=>"conflict", Err(e)=>return Err(backend(e.to_string())) };
        let after=crate::storediff::snapshot::work_tables(tx).map_err(backend)?;
        if outcome != "committed" && after != before { return Err(backend("noncommit changed durable work".into())); }
        if outcome == "committed" {
            let expected_fence = (original_fence + 1).to_string();
            let receipt_count: i64 = c.query_row("SELECT count(*) FROM work_evidence WHERE id='evidence-report-receipt-attempt' AND session_id='session'", [], |row| row.get(0)).map_err(|e| backend(e.to_string()))?;
            if after.pointer("/tasks/0/1/fence").and_then(Value::as_str) != Some(expected_fence.as_str()) || after.pointer("/attempts/0/1/state/kind").and_then(Value::as_str) != Some("reconciled") || after.pointer("/leases/0/1/state/kind").and_then(Value::as_str) != Some("released") || receipt_count != 1 { return Err(backend("committed report projection differs from durable state".into())); }
        }
        Ok(outcome)
    }).map_err(fail)?;
    let mut projected = state.clone();
    if result == "committed" {
        projected["liveLease"] = Value::Null;
        projected["receipt"] = json!({"lease":lease_value,"payload":payload});
        projected["reconciliationWrites"] = json!((old_writes + 1).to_string());
    }
    Ok(json!([projected,{"kind":result,"fields":{}}]))
}
