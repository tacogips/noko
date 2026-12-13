use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_sqlitex::turso::params;

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "fenceExample",
        kind: AdapterKind::Exempt(Exemption::ModelFixture),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "exampleDecision",
        kind: AdapterKind::Exempt(Exemption::ModelFixture),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "exampleState",
        kind: AdapterKind::Exempt(Exemption::ModelFixture),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "reservationExample",
        kind: AdapterKind::Exempt(Exemption::ModelFixture),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "sealingExample",
        kind: AdapterKind::Exempt(Exemption::ModelFixture),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "noLive",
        kind: AdapterKind::Relational {
            call: no_live,
            relation: same_verdict,
            why: "The work-store one-live-per-task unique index enforces the modeled prepared/running predicate; deterministic numeric identifiers are mapped to prefixed strings.",
        },
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "singleLive",
        kind: AdapterKind::Relational {
            call: single_live,
            relation: same_verdict,
            why: "The work-store one-live-per-task unique index enforces the modeled prepared/running predicate; deterministic numeric identifiers are mapped to prefixed strings.",
        },
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "pendingCancellation",
        kind: AdapterKind::Relational {
            call: pending_cancellation,
            relation: same_verdict,
            why: "The model acknowledged flag is represented by the inverse persisted pending flag; absent records remain absent and numeric IDs map to prefixed session IDs.",
        },
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "reserveAttempt",
        kind: AdapterKind::Exempt(Exemption::CoveredByStorediff { op: "work.request" }),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "authorizeLaunch",
        kind: AdapterKind::Exempt(Exemption::CoveredByStorediff {
            op: "work.authorize_launch",
        }),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "recoverPreLaunch",
        kind: AdapterKind::Exempt(Exemption::CoveredByStorediff {
            op: "work.recover_pre_launch",
        }),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "reconcileAttempt",
        kind: AdapterKind::Exempt(Exemption::CoveredByStorediff {
            op: "work.reconcile",
        }),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "requestCancellation",
        kind: AdapterKind::Exempt(Exemption::CoveredByStorediff { op: "work.cancel" }),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "fenceOrphan",
        kind: AdapterKind::Exempt(Exemption::CoveredByStorediff {
            op: "work.fence_orphan",
        }),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "sealHandover",
        kind: AdapterKind::Exempt(Exemption::CoveredByStorediff {
            op: "work.seal_handover",
        }),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "applyDecision",
        kind: AdapterKind::Exempt(Exemption::CoveredByStorediff {
            op: "work.apply_decision",
        }),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "grantTakeover",
        kind: AdapterKind::Exempt(Exemption::CoveredByStorediff {
            op: "work.reserve_takeover",
        }),
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "DecisionRec.samePayload",
        kind: AdapterKind::Relational {
            call: same_payload,
            relation: same_verdict,
            why: "For start/system decisions the modeled payload and result are encoded in the Rust reason, while creation time is ignored by both representations.",
        },
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "evaluateCompletion",
        kind: AdapterKind::Relational {
            call: completion,
            relation: same_verdict,
            why: "Both sides evaluate required gates; completed sessions and findings attached to declared required gates define the common domain. Model pending maps to Rust GateDecision::Rejected; Rust diagnostic details are projected to the verdict.",
        },
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "TaskState.isTerminal",
        kind: AdapterKind::Direct { call: terminal },
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "AttemptRec.live",
        kind: AdapterKind::Relational {
            call: attempt_live,
            relation: same_verdict,
            why: "The work-store one-live-per-task unique index enforces the modeled prepared/running predicate; deterministic numeric identifiers are mapped to prefixed strings.",
        },
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "heartbeat",
        kind: AdapterKind::Relational {
            call: heartbeat,
            relation: same_verdict,
            why: "A live attempt and active unexpired lease are installed with the modeled task fence; the comparison projects the lease update to its success flag.",
        },
    },
    AdapterEntry {
        module: "Runtime.WorkRuntime",
        function: "FindingRec.blocking",
        kind: AdapterKind::Direct { call: blocking },
    },
];

fn variant<'a>(v: &'a serde_json::Value, key: &str) -> Result<&'a str, AdapterError> {
    v.get(key)
        .and_then(|x| x.get("kind"))
        .and_then(|x| x.as_str())
        .ok_or_else(|| AdapterError::Decode(format!("missing variant {key}")))
}
fn terminal(v: &serde_json::Value) -> Result<serde_json::Value, AdapterError> {
    let state: noko_work::enums::TaskState =
        serde_json::from_value(serde_json::Value::String(variant(v, "a")?.to_owned()))
            .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(serde_json::json!(state.is_terminal()))
}
fn blocking(v: &serde_json::Value) -> Result<serde_json::Value, AdapterError> {
    use noko_work::decide::completion::{Finding, FindingSeverity, FindingStatus};
    let f = v
        .get("f")
        .ok_or_else(|| AdapterError::Decode("missing finding".into()))?;
    let severity = match variant(f, "severity")? {
        "low" => FindingSeverity::Low,
        "medium" => FindingSeverity::Medium,
        "high" => FindingSeverity::High,
        "critical" => FindingSeverity::Critical,
        _ => return Err(AdapterError::Decode("invalid severity".into())),
    };
    let status = match variant(f, "status")? {
        "open" => FindingStatus::Open,
        "resolved" => FindingStatus::Resolved,
        "dismissed" => FindingStatus::Dismissed,
        _ => return Err(AdapterError::Decode("invalid status".into())),
    };
    let finding = Finding {
        fingerprint: "finding".into(),
        gate_id: "gate".into(),
        severity,
        status,
    };
    Ok(serde_json::json!(finding.blocks_completion()))
}

fn same_verdict(
    _: &serde_json::Value,
    actual: &serde_json::Value,
    expected: &serde_json::Value,
) -> bool {
    actual == expected
}
fn completion(v: &serde_json::Value) -> Result<serde_json::Value, AdapterError> {
    use noko_session::model::SessionStatus;
    use noko_work::attempt::AttemptOutcome;
    use noko_work::decide::completion::{
        CompletionContract, CompletionLedger, CompletionVerdict, GateDeclaration,
        evaluate_completion,
    };
    use noko_workflow::loop_evidence::{GateDecision, GateResult, SeverityCounts};
    let gates = v
        .get("gates")
        .and_then(|x| x.as_array())
        .ok_or_else(|| AdapterError::Decode("gates".into()))?;
    let findings = v
        .get("findings")
        .and_then(|x| x.as_array())
        .ok_or_else(|| AdapterError::Decode("findings".into()))?;
    let mut contract = CompletionContract::default();
    let mut results = Vec::new();
    for gate in gates {
        let id = gate
            .get("gateId")
            .and_then(|x| x.as_str())
            .ok_or_else(|| AdapterError::Decode("gate id".into()))?
            .to_owned();
        let required = gate
            .get("required")
            .and_then(|x| x.as_bool())
            .ok_or_else(|| AdapterError::Decode("required".into()))?;
        contract.gates.push(GateDeclaration {
            id: id.clone(),
            step_id: "step".into(),
            required,
        });
        let decision = match variant(gate, "outcome")? {
            "accepted" => GateDecision::Accepted,
            "pending" | "rejected" => GateDecision::Rejected,
            _ => return Err(AdapterError::Decode("outcome".into())),
        };
        results.push(GateResult {
            gate_id: id,
            step_id: "step".into(),
            step_execution_id: "execution".into(),
            decision,
            severity_counts: SeverityCounts::default(),
            blocking_findings: vec![],
            evidence_refs: vec![],
            rerun_policy: None,
            residual_risks: vec![],
            accepted_at: None,
            diagnostics: vec![],
        });
    }
    let mut ledger = CompletionLedger::default();
    for f in findings {
        let id = f
            .get("gateId")
            .and_then(|x| x.as_str())
            .ok_or_else(|| AdapterError::Decode("finding gate".into()))?;
        if !contract.gates.iter().any(|g| g.required && g.id == id) {
            return Err(AdapterError::Domain(
                "finding outside required gates".into(),
            ));
        }
        let severity = match variant(f, "severity")? {
            "low" => noko_work::decide::completion::FindingSeverity::Low,
            "medium" => noko_work::decide::completion::FindingSeverity::Medium,
            "high" => noko_work::decide::completion::FindingSeverity::High,
            "critical" => noko_work::decide::completion::FindingSeverity::Critical,
            _ => return Err(AdapterError::Decode("severity".into())),
        };
        let status = match variant(f, "status")? {
            "open" => noko_work::decide::completion::FindingStatus::Open,
            "resolved" => noko_work::decide::completion::FindingStatus::Resolved,
            "dismissed" => noko_work::decide::completion::FindingStatus::Dismissed,
            _ => return Err(AdapterError::Decode("status".into())),
        };
        ledger
            .findings
            .push(noko_work::decide::completion::Finding {
                fingerprint: "finding".into(),
                gate_id: id.into(),
                severity,
                status,
            });
    }
    let outcome = AttemptOutcome {
        session_status: SessionStatus::Completed,
        failure_kind: None,
        gate_results: results,
        costs: vec![],
    };
    let result = match evaluate_completion(&contract, &outcome, &ledger) {
        CompletionVerdict::Satisfied => "satisfied",
        CompletionVerdict::Unmet(_) => "unmet",
    };
    Ok(serde_json::json!({"kind":result,"fields":{}}))
}

fn same_payload(v: &serde_json::Value) -> Result<serde_json::Value, AdapterError> {
    use noko_work::{
        ids::{DecisionId, TaskId},
        records::{Decision, DecisionKind, DecisionProducer},
    };
    fn convert(v: &serde_json::Value) -> Result<Decision, AdapterError> {
        if variant(v, "kind")? != "start" || variant(v, "producer")? != "system" {
            return Err(AdapterError::Domain("only start/system decisions".into()));
        }
        let id = v
            .get("taskId")
            .and_then(|x| x.as_str())
            .ok_or_else(|| AdapterError::Decode("taskId".into()))?;
        let payload = v
            .get("payload")
            .and_then(|x| x.as_str())
            .ok_or_else(|| AdapterError::Decode("payload".into()))?;
        let result = variant(v, "result")?;
        let time = v
            .get("createdAt")
            .and_then(|x| x.as_str())
            .and_then(|x| x.parse::<i64>().ok())
            .and_then(|x| chrono::DateTime::from_timestamp(x, 0))
            .ok_or_else(|| AdapterError::Decode("createdAt".into()))?;
        Ok(Decision {
            id: DecisionId::new("decision").map_err(|e| AdapterError::Domain(e.to_string()))?,
            task_id: TaskId::new(format!("task-{id}"))
                .map_err(|e| AdapterError::Domain(e.to_string()))?,
            attempt_id: None,
            producer: DecisionProducer::System,
            kind: DecisionKind::Start,
            reason: format!("{payload}:{result}"),
            caused_by: vec![],
            created_at: time,
        })
    }
    let a = convert(v.get("a").ok_or_else(|| AdapterError::Decode("a".into()))?)?;
    let b = convert(v.get("b").ok_or_else(|| AdapterError::Decode("b".into()))?)?;
    Ok(serde_json::json!(a.equal_ignoring_created_at(&b)))
}

fn heartbeat(v: &serde_json::Value) -> Result<serde_json::Value, AdapterError> {
    let parse = |x: &serde_json::Value| {
        x.as_str()
            .and_then(|s| s.parse::<u64>().ok())
            .filter(|n| *n <= i64::MAX as u64)
            .ok_or_else(|| AdapterError::Decode("fence".into()))
    };
    let task = v
        .get("task")
        .ok_or_else(|| AdapterError::Decode("task".into()))?;
    let fence = parse(&task["fence"])?;
    let supplied = parse(&v["fence"])?;
    let dir = tempfile::TempDir::new().map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let root = dir
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let db =
        noko_store_sqlite::schema::open(&root).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let store = noko_store_sqlite::session::SqliteStore::from_database(db);
    let now = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
        .map_err(|e| AdapterError::Rust(e.to_string()))?
        .to_utc();
    let result = store.immediate_transaction(|tx| {
        let err = |e: String| noko_session::store::StoreError::Backend(e);
        noko_work::workstore::schema::initialize(tx, &root.join("runtime-message-log.sqlite")).map_err(|e| err(e.to_string()))?;
        tx.connection().execute_batch("INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}'); INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES ('task','intent',1,0,'running','{}'); INSERT INTO work_attempts(session_id,attempt_id,task_id,state,launch_phase) VALUES ('session','attempt','task','running','nodeStarted'); INSERT INTO work_leases(session_id,fence,state,expires_at) VALUES ('session',0,'active','2026-01-01T00:05:00Z');").map_err(|e| err(e.to_string()))?;
        tx.connection().execute("UPDATE work_tasks SET fence=?1 WHERE id='task'", params![fence as i64]).map_err(|e| err(e.to_string()))?;
        tx.connection().execute("UPDATE work_leases SET fence=?1 WHERE session_id='session'", params![fence as i64]).map_err(|e| err(e.to_string()))?;
        noko_work::workstore::lease::heartbeat(tx, "session", supplied, now, now + chrono::Duration::minutes(1)).map_err(|e| err(e.to_string()))
    }).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(serde_json::json!(result))
}

fn live_index(v: &serde_json::Value, append: Option<&str>) -> Result<bool, AdapterError> {
    let attempts = v
        .get("attempts")
        .and_then(|x| x.as_array())
        .ok_or_else(|| AdapterError::Decode("attempts".into()))?;
    let dir = tempfile::TempDir::new().map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let root = dir
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let db =
        noko_store_sqlite::schema::open(&root).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let store = noko_store_sqlite::session::SqliteStore::from_database(db);
    let valid = store.immediate_transaction(|tx| {
        let err = |e: String| noko_session::store::StoreError::Backend(e);
        noko_work::workstore::schema::initialize(tx, &root.join("runtime-message-log.sqlite")).map_err(|e| err(e.to_string()))?;
        tx.connection().execute("INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}')", []).map_err(|e| err(e.to_string()))?;
        let insert = |id: String, task: String, state: &str| -> Result<bool, noko_session::store::StoreError> {
            tx.connection().execute("INSERT OR IGNORE INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES (?1,'intent',1,0,'running','{}')", params![&task]).map_err(|e| err(e.to_string()))?;
            let changed = tx.connection().execute("INSERT OR IGNORE INTO work_attempts(session_id,attempt_id,task_id,state,launch_phase) VALUES (?1,?1,?2,?3,'reserved')", params![id.as_str(), task.as_str(), state]).map_err(|e| err(e.to_string()))?;
            Ok(changed == 1)
        };
        for pair in attempts {
            let id = pair[0].as_str().ok_or_else(|| err("attempt id".into()))?;
            let record = &pair[1];
            let task = record["taskId"].as_str().ok_or_else(|| err("task id".into()))?;
            let state = variant(record, "state").map_err(|e| err(e.to_string()))?;
            if !insert(format!("attempt-{id}"), format!("task-{task}"), state)? { return Ok(false); }
        }
        if let Some(task) = append { return insert("probe".into(), format!("task-{task}"), "prepared"); }
        Ok(true)
    }).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(valid)
}
fn no_live(v: &serde_json::Value) -> Result<serde_json::Value, AdapterError> {
    let id = v["taskId"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("taskId".into()))?;
    Ok(serde_json::json!(live_index(&v["s"], Some(id))?))
}
fn single_live(v: &serde_json::Value) -> Result<serde_json::Value, AdapterError> {
    Ok(serde_json::json!(live_index(&v["s"], None)?))
}
fn attempt_live(v: &serde_json::Value) -> Result<serde_json::Value, AdapterError> {
    let a = &v["a"];
    let task = a["taskId"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("taskId".into()))?;
    let state = serde_json::json!({"attempts":[["1",a]]});
    Ok(serde_json::json!(!live_index(&state, Some(task))?))
}

fn pending_cancellation(v: &serde_json::Value) -> Result<serde_json::Value, AdapterError> {
    let id = v["id"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("id".into()))?;
    let entries = v["s"]["cancellations"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("cancellations".into()))?;
    let dir = tempfile::TempDir::new().map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let root = dir
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let db =
        noko_store_sqlite::schema::open(&root).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let store = noko_store_sqlite::session::SqliteStore::from_database(db);
    store.immediate_transaction(|tx| {
        let err = |e: String| noko_session::store::StoreError::Backend(e);
        noko_work::workstore::schema::initialize(tx, &root.join("runtime-message-log.sqlite")).map_err(|e| err(e.to_string()))?;
        for pair in entries {
            let id = pair[0].as_str().ok_or_else(|| err("id".into()))?;
            let acknowledged = pair[1]["acknowledged"].as_bool().ok_or_else(|| err("acknowledged".into()))?;
            tx.connection().execute("INSERT INTO work_cancellations(session_id,pending,pending_handover) VALUES (?1,?2,0)", params![format!("session-{id}"), if acknowledged { "0" } else { "1" }]).map_err(|e| err(e.to_string()))?;
        }
        Ok(())
    }).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let flags = noko_work::workstore::cancel::attempt_cancellation(&root, &format!("session-{id}"))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(serde_json::json!(
        flags.is_some_and(|f| f.pending || f.pending_handover)
    ))
}
