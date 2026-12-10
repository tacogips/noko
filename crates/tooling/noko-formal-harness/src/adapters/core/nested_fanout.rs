use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_runner::runner::fanout::policy::{self, BranchDisposition, BranchOutcome, JoinDecision};
use noko_session::{FailureKind, SessionStatus};
use noko_workflow::fanout::FanoutFailurePolicy;
use serde_json::{Value, json};

fn effective_budget(args: &Value) -> Result<Value, AdapterError> {
    use noko_session::{SessionId, SessionSnapshot};
    use noko_workflow::model::WorkflowId;
    let num = |key: &str| {
        args[key]
            .as_str()
            .and_then(|s| s.parse::<u64>().ok())
            .ok_or_else(|| AdapterError::Decode(format!("invalid {key}")))
    };
    let base = num("max")?;
    let epoch = num("epoch")?;
    let id = SessionId::new("formal-child").map_err(|e| AdapterError::Rust(e.to_string()))?;
    let now = chrono::DateTime::from_timestamp(0, 0)
        .ok_or_else(|| AdapterError::Rust("invalid timestamp".into()))?;
    let child = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("formal-workflow")
            .map_err(|e| AdapterError::Rust(e.to_string()))?,
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({"fanoutBudget":{"epoch":epoch}}),
    };
    Ok(json!(
        noko_runner::formal_hooks::effective_maximum(base, &child).to_string()
    ))
}

fn effective_budget_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    let Some(value) = expected.as_str().and_then(|s| s.parse::<u128>().ok()) else {
        return false;
    };
    actual.as_str().and_then(|s| s.parse::<u64>().ok()) == Some(value.min(u64::MAX as u128) as u64)
}

fn tag(v: &Value) -> Result<&str, AdapterError> {
    v.get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("missing kind".into()))
}
fn outcome(v: &Value) -> Result<BranchOutcome, AdapterError> {
    let index = v
        .get("index")
        .and_then(Value::as_str)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| AdapterError::Decode("invalid index".into()))?;
    let (status, failure_kind) = match tag(&v["status"])? {
        "created" => (SessionStatus::Created, None),
        "running" => (SessionStatus::Running, None),
        "suspended" => (SessionStatus::Suspended, None),
        "completed" => (SessionStatus::Completed, None),
        "failedMaxSteps" => (SessionStatus::Failed, Some(FailureKind::MaxStepsExceeded)),
        "failedOther" => (SessionStatus::Failed, Some(FailureKind::AdapterFailure)),
        "cancelled" => (SessionStatus::Cancelled, None),
        "skipped" => (SessionStatus::Failed, Some(FailureKind::PolicyBlocked)),
        _ => return Err(AdapterError::Decode("invalid branch status".into())),
    };
    Ok(BranchOutcome {
        index,
        status,
        failure_kind,
        output: None,
    })
}
fn classify(args: &Value) -> Result<Value, AdapterError> {
    let o = json!({"index":"0", "status":args["_a"]});
    let kind = match policy::classify(&outcome(&o)?) {
        BranchDisposition::Pending => "activeRunning",
        BranchDisposition::Resumable => "resumable",
        BranchDisposition::Completed => "terminalCompleted",
        BranchDisposition::Failed => "terminalFailed",
    };
    Ok(json!({"kind":kind,"fields":{}}))
}
fn predicate(args: &Value, which: &str) -> Result<Value, AdapterError> {
    let d = policy::classify(&outcome(&args["outcome"])?);
    Ok(json!(match which {
        "completed" => d == BranchDisposition::Completed,
        "failure" => d == BranchDisposition::Failed,
        _ => matches!(d, BranchDisposition::Pending | BranchDisposition::Resumable),
    }))
}
fn completed(args: &Value) -> Result<Value, AdapterError> {
    predicate(args, "completed")
}
fn failure(args: &Value) -> Result<Value, AdapterError> {
    predicate(args, "failure")
}
fn pending(args: &Value) -> Result<Value, AdapterError> {
    predicate(args, "pending")
}
fn settle(args: &Value) -> Result<Value, AdapterError> {
    let policy = match tag(&args["policy"])? {
        "failFast" => FanoutFailurePolicy::FailFast,
        "collectAll" => FanoutFailurePolicy::CollectAll,
        "collectPartial" => FanoutFailurePolicy::CollectPartial,
        _ => return Err(AdapterError::Decode("invalid policy".into())),
    };
    let input = args["outcomes"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("invalid outcomes".into()))?;
    let outcomes = input.iter().map(outcome).collect::<Result<Vec<_>, _>>()?;
    if outcomes.windows(2).any(|w| w[0].index >= w[1].index) {
        return Err(AdapterError::Domain(
            "indices must be strictly increasing".into(),
        ));
    }
    let (kind, completed, failed) = match policy::settle(policy, &outcomes) {
        JoinDecision::Pending => return Ok(json!({"kind":"pending","fields":{}})),
        JoinDecision::Succeeded { completed, failed } => ("succeeded", completed, failed),
        JoinDecision::Failed { completed, failed } => ("failed", completed, failed),
    };
    let select = |items: Vec<BranchOutcome>| -> Vec<Value> {
        items
            .iter()
            .filter_map(|item| {
                outcomes
                    .iter()
                    .position(|o| o.index == item.index)
                    .map(|i| input[i].clone())
            })
            .collect()
    };
    Ok(
        json!({"kind":kind,"fields":{"completed":select(completed),"failedBranches":select(failed)}}),
    )
}

fn ids(v: &Value) -> Result<Vec<String>, AdapterError> {
    v.as_array()
        .ok_or_else(|| AdapterError::Decode("expected id list".into()))?
        .iter()
        .map(|x| {
            x.as_str()
                .and_then(|s| s.parse::<u64>().ok())
                .map(|n| n.to_string())
                .ok_or_else(|| AdapterError::Decode("invalid id".into()))
        })
        .collect()
}
fn dependency_wave(args: &Value) -> Result<Value, AdapterError> {
    use noko_workflow::fanout::{Branch, select_wave};
    use std::collections::BTreeSet;
    // Separate namespaces preserve Lean semantics: select_wave excludes completed branch IDs.
    let branches = ids(&args["branches"])?;
    let completed = ids(&args["completed"])?;
    let rows = args["dependencies"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("invalid dependencies".into()))?;
    let mut graph = Vec::new();
    let mut all_deps = BTreeSet::new();
    for (index, id) in branches.iter().enumerate() {
        let row = rows.iter().find(|r| r["id"].as_str() == Some(id));
        let deps = row
            .map(|r| ids(&r["deps"]))
            .transpose()?
            .unwrap_or_default();
        all_deps.extend(deps.iter().cloned());
        graph.push(Branch {
            id: format!("b{index}"),
            depends_on: deps.iter().map(|d| format!("d{d}")).collect(),
        });
    }
    graph.extend(all_deps.into_iter().map(|d| Branch {
        id: format!("d{d}"),
        depends_on: vec![],
    }));
    let complete = completed.iter().map(|d| format!("d{d}")).collect();
    let result = select_wave(&graph, &complete).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(
        branches
            .iter()
            .enumerate()
            .filter(|(i, _)| result.contains(&format!("b{i}")))
            .map(|(_, id)| id)
            .collect::<Vec<_>>()
    ))
}
fn graph_operation(args: &Value, blocked: bool) -> Result<Value, AdapterError> {
    use noko_runner::runner::fanout::dependencies::{self, PinnedBranch, PinnedGraph};
    use noko_session::{LocalFanoutReceipt, LocalFanoutStatus};
    use std::collections::BTreeMap;
    let rows = args["graph"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("invalid graph".into()))?;
    let branches = rows
        .iter()
        .enumerate()
        .map(|(index, row)| {
            Ok(PinnedBranch {
                index,
                id: row["id"]
                    .as_str()
                    .and_then(|s| s.parse::<u64>().ok())
                    .map(|n| n.to_string())
                    .ok_or_else(|| AdapterError::Decode("invalid id".into()))?,
                item: Value::Null,
                depends_on: ids(&row["deps"])?,
                pre_completed_depends_on: vec![],
            })
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    let graph = PinnedGraph {
        branches,
        completed_branch_ids_digest: None,
    };
    let mut receipts = BTreeMap::new();
    for row in args["receipts"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("invalid receipts".into()))?
    {
        let id = row["id"]
            .as_str()
            .and_then(|s| s.parse::<u64>().ok())
            .map(|n| n.to_string())
            .ok_or_else(|| AdapterError::Decode("invalid id".into()))?;
        let status = match tag(&row["status"])? {
            "completed" => LocalFanoutStatus::Completed,
            "failed" => LocalFanoutStatus::Failed,
            "cancelled" => LocalFanoutStatus::Cancelled,
            "skipped" => LocalFanoutStatus::Skipped,
            _ => return Err(AdapterError::Decode("invalid receipt".into())),
        };
        if receipts
            .insert(
                id,
                LocalFanoutReceipt {
                    status,
                    output: None,
                    failure_kind: None,
                    blocked_by: vec![],
                },
            )
            .is_some()
        {
            return Err(AdapterError::Domain("duplicate receipt".into()));
        }
    }
    let result = if blocked {
        let p = match tag(&args["policy"])? {
            "failFast" => FanoutFailurePolicy::FailFast,
            "collectAll" => FanoutFailurePolicy::CollectAll,
            "collectPartial" => FanoutFailurePolicy::CollectPartial,
            _ => return Err(AdapterError::Decode("invalid policy".into())),
        };
        dependencies::blocked(p, &graph, &receipts)
    } else {
        dependencies::ready(&graph, &receipts)
    };
    Ok(json!(result))
}
fn ready(args: &Value) -> Result<Value, AdapterError> {
    graph_operation(args, false)
}
fn blocked(args: &Value) -> Result<Value, AdapterError> {
    graph_operation(args, true)
}

fn receipt_failure(args: &Value) -> Result<Value, AdapterError> {
    let receipts = if args["receipt"].is_null() {
        vec![]
    } else {
        vec![json!({"id":"1","status":args["receipt"]})]
    };
    let blocked = blocked(
        &json!({"policy":{"kind":"collectAll","fields":{}},"graph":[{"id":"0","deps":["1"]}],"receipts":receipts}),
    )?;
    Ok(json!(!blocked.as_array().is_none_or(Vec::is_empty)))
}

// The input and completion lists are restricted to unique, completed branches.
// The runner settlement sorts these results by their original branch index.
fn input_ordered(args: &Value) -> Result<Value, AdapterError> {
    let input = args["input"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("invalid input".into()))?;
    let completion = args["completionOrder"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("invalid completion order".into()))?;
    let mut previous = None;
    for value in input {
        let branch = outcome(value)?;
        if branch.status != SessionStatus::Completed || previous.is_some_and(|p| p >= branch.index)
        {
            return Err(AdapterError::Domain(
                "input must contain unique, ordered completed branches".into(),
            ));
        }
        previous = Some(branch.index);
    }
    let mut branches = Vec::new();
    for value in completion {
        if !input.contains(value)
            || branches
                .iter()
                .any(|o: &BranchOutcome| o.index == outcome(value).map_or(usize::MAX, |b| b.index))
        {
            return Err(AdapterError::Domain(
                "completion order must be a unique subset of input".into(),
            ));
        }
        branches.push(outcome(value)?);
    }
    let JoinDecision::Succeeded { completed, .. } =
        policy::settle(FanoutFailurePolicy::CollectAll, &branches)
    else {
        return Err(AdapterError::Rust(
            "completed outcomes did not settle".into(),
        ));
    };
    Ok(json!(
        completed
            .iter()
            .filter_map(|o| input
                .iter()
                .find(|v| outcome(v).is_ok_and(|b| b.index == o.index)))
            .collect::<Vec<_>>()
    ))
}

static NEXT_DIR: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
struct Scratch(std::path::PathBuf);
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
fn journal_fixture<T>(
    f: impl FnOnce(
        &noko_store_sqlite::Tx<'_>,
        &noko_session::model::NestedReservation,
    ) -> Result<T, AdapterError>,
) -> Result<T, AdapterError> {
    use noko_session::model::{
        ExecutionId, InvocationKey, NestedInvocationKind, NestedReservation, SessionId,
    };
    use std::os::unix::fs::DirBuilderExt;
    use std::sync::atomic::Ordering;
    let parent = std::path::PathBuf::from("target/formal-nested-fanout");
    std::fs::create_dir_all(&parent).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let scratch = loop {
        let path = parent.join(format!(
            "{}-{}",
            std::process::id(),
            NEXT_DIR.fetch_add(1, Ordering::Relaxed)
        ));
        match std::fs::DirBuilder::new().mode(0o700).create(&path) {
            Ok(()) => break Scratch(path),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(AdapterError::Rust(e.to_string())),
        }
    };
    let mut db = noko_store_sqlite::schema::open(&scratch.0)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let transaction = db
        .connection_mut()
        .transaction()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let tx = noko_store_sqlite::Tx::new(&transaction);
    let parent = SessionId::new("parent").map_err(|e| AdapterError::Rust(e.to_string()))?;
    let execution = ExecutionId::new("exec").map_err(|e| AdapterError::Rust(e.to_string()))?;
    let request = NestedReservation {
        key: InvocationKey::derive(&parent, &execution, "branch"),
        parent_session_id: parent,
        source_step_execution_id: execution,
        branch_id: "branch".into(),
        kind: NestedInvocationKind::Fanout,
        child_session_id: SessionId::new("child").map_err(|e| AdapterError::Rust(e.to_string()))?,
        metadata: json!({}),
    };
    f(&tx, &request)
}
fn phase(v: &Value) -> Result<noko_session::model::NestedInvocationPhase, AdapterError> {
    use noko_session::model::NestedInvocationPhase as P;
    match tag(v)? {
        "prepared" => Ok(P::Prepared),
        "childTerminal" => Ok(P::ChildTerminal),
        "delivered" => Ok(P::Delivered),
        "recoveryRequired" => Ok(P::RecoveryRequired),
        _ => Err(AdapterError::Decode("invalid phase".into())),
    }
}
fn phase_json(p: noko_session::model::NestedInvocationPhase) -> Value {
    use noko_session::model::NestedInvocationPhase as P;
    json!({"kind":match p { P::Prepared => "prepared", P::ChildTerminal => "childTerminal", P::Delivered => "delivered", P::RecoveryRequired => "recoveryRequired" },"fields":{}})
}
fn advance_phase(args: &Value) -> Result<Value, AdapterError> {
    let cur = phase(&args["cur"])?;
    let next = phase(&args["next"])?;
    journal_fixture(|tx, request| {
        use noko_store_sqlite::journal;
        journal::reserve(tx, request).map_err(|e| AdapterError::Rust(e.to_string()))?;
        journal::advance(tx, &request.key, cur).map_err(|e| AdapterError::Rust(e.to_string()))?;
        Ok(match journal::advance(tx, &request.key, next) {
            Ok(entry) => phase_json(entry.phase),
            Err(noko_session::StoreError::InvocationConflict) => Value::Null,
            Err(e) => return Err(AdapterError::Rust(e.to_string())),
        })
    })
}
fn backward(args: &Value) -> bool {
    use noko_session::model::NestedInvocationPhase as P;
    matches!((phase(&args["cur"]), phase(&args["next"])), (Ok(cur), Ok(next)) if cur != P::RecoveryRequired && next < cur)
}
fn backward_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    backward(args) && expected.is_null() && actual == &args["cur"]
}
fn can_run_child(args: &Value) -> Result<Value, AdapterError> {
    let p = phase(&args["phase"])?;
    journal_fixture(|tx, request| {
        use noko_store_sqlite::journal;
        journal::reserve(tx, request).map_err(|e| AdapterError::Rust(e.to_string()))?;
        journal::advance(tx, &request.key, p).map_err(|e| AdapterError::Rust(e.to_string()))?;
        Ok(json!(
            journal::ensure_child_allowed(tx, &request.key).is_ok()
        ))
    })
}
fn reserve_journal(args: &Value) -> Result<Value, AdapterError> {
    let incoming = args["incomingDigest"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("incomingDigest".into()))?
        .parse::<u64>()
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    journal_fixture(|tx, request| {
        use noko_store_sqlite::journal;
        let existing = &args["existing"];
        if !existing.is_null() {
            let digest = existing["digest"]
                .as_str()
                .ok_or_else(|| AdapterError::Decode("digest".into()))?
                .parse::<u64>()
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            let mut old = request.clone();
            old.metadata = json!({"digest": digest.to_string()});
            journal::reserve(tx, &old).map_err(|e| AdapterError::Rust(e.to_string()))?;
            journal::advance(tx, &request.key, phase(&existing["phase"])?)
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            let delivered = existing["parentDelivered"]
                .as_bool()
                .ok_or_else(|| AdapterError::Decode("parentDelivered".into()))?;
            parent_fixture(tx, request, delivered)?;
        }
        let mut new = request.clone();
        new.metadata = json!({"digest": incoming.to_string()});
        Ok(match journal::reserve(tx, &new) {
            Ok(entry) => {
                let delivered = if existing.is_null() {
                    false
                } else {
                    parent_has_message(tx, request)?
                };
                json!({"ok":{"digest":entry.reservation.metadata["digest"],"phase":phase_json(entry.phase),"parentDelivered":delivered}})
            }
            Err(noko_session::StoreError::InvocationConflict) => json!({"error":null}),
            Err(e) => return Err(AdapterError::Rust(e.to_string())),
        })
    })
}

fn parent_fixture(
    tx: &noko_store_sqlite::Tx<'_>,
    request: &noko_session::model::NestedReservation,
    delivered: bool,
) -> Result<noko_session::model::WorkflowMessage, AdapterError> {
    use noko_session::model::{
        CommunicationId, MessageDeliveryKind, MessageLifecycleStatus, SessionSnapshot,
        WorkflowMessage,
    };
    use noko_store_sqlite::{journal, session};
    use noko_workflow::model::{StepId, WorkflowId};
    let now = chrono::DateTime::from_timestamp(0, 0)
        .ok_or_else(|| AdapterError::Rust("invalid fixed timestamp".into()))?;
    let message = WorkflowMessage {
        communication_id: CommunicationId::new(
            journal::communication_id(&request.key)
                .map_err(|e| AdapterError::Rust(e.to_string()))?,
        )
        .map_err(|e| AdapterError::Rust(e.to_string()))?,
        from_step_id: StepId::new("source").map_err(|e| AdapterError::Rust(e.to_string()))?,
        to_step_id: StepId::new("target").map_err(|e| AdapterError::Rust(e.to_string()))?,
        source_step_execution_id: request.source_step_execution_id.clone(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Fanout,
        payload: json!({}),
        created_order: 1,
        created_at: now,
        transition_condition: None,
    };
    let snapshot = SessionSnapshot {
        session_id: request.parent_session_id.clone(),
        root_session_id: request.parent_session_id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").map_err(|e| AdapterError::Rust(e.to_string()))?,
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: if delivered {
            vec![message.clone()]
        } else {
            vec![]
        },
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    session::save(tx, &snapshot).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(message)
}
fn parent_has_message(
    tx: &noko_store_sqlite::Tx<'_>,
    request: &noko_session::model::NestedReservation,
) -> Result<bool, AdapterError> {
    let parent = noko_store_sqlite::session::load(tx, &request.parent_session_id)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let id = noko_store_sqlite::journal::communication_id(&request.key)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(parent
        .messages
        .iter()
        .any(|message| message.communication_id.as_str() == id))
}
// The model retains its input phase while Rust's delivery advances the journal.
fn deliver_parent(args: &Value) -> Result<Value, AdapterError> {
    let record = &args["rec"];
    if phase(&record["phase"])? != noko_session::model::NestedInvocationPhase::Prepared {
        return Err(AdapterError::Domain(
            "delivery fixture models prepared records".into(),
        ));
    }
    let delivered = record["parentDelivered"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("parentDelivered".into()))?;
    record["digest"]
        .as_str()
        .and_then(|s| s.parse::<u64>().ok())
        .ok_or_else(|| AdapterError::Decode("digest".into()))?;
    journal_fixture(|tx, request| {
        let message = parent_fixture(tx, request, false)?;
        noko_store_sqlite::journal::reserve(tx, request)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        if delivered {
            noko_store_sqlite::journal::deliver(tx, &request.key, &message)
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
        }
        let added = noko_store_sqlite::journal::deliver(tx, &request.key, &message)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let mut projected = record.clone();
        projected["parentDelivered"] = json!(parent_has_message(tx, request)?);
        Ok(json!([projected, if added { "1" } else { "0" }]))
    })
}
fn item_branches(args: &Value) -> Result<Value, AdapterError> {
    let items = ids(&args["items"])?;
    if items.len() > 256 {
        return Err(AdapterError::Domain("at most 256 items".into()));
    }
    let declaration = noko_workflow::fanout::FanoutDeclaration {
        group_id: Some("group".into()),
        items_from: Some("/items".into()),
        ..Default::default()
    };
    let wave = noko_runner::runner::fanout::plan_wave(&declaration, &json!({"items":items}), 256)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(
        wave.branches
            .iter()
            .map(|branch| json!([branch.index.to_string(), branch.item]))
            .collect::<Vec<_>>()
    ))
}
fn projected_delivery(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "classifyFanoutBranchState",
        kind: AdapterKind::Direct { call: classify },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "isCompleted",
        kind: AdapterKind::Direct { call: completed },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "isFailure",
        kind: AdapterKind::Direct { call: failure },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "isPending",
        kind: AdapterKind::Direct { call: pending },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "mayStart",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-runner",
            item: "runner::fanout::concurrent::execute",
            why: "runner::fanout::concurrent::execute: semaphore acquisition and futures scheduling combine admission with execution; exposing the pure model transition requires separating scheduling from effects.",
        }),
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "schedulerStep",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-runner",
            item: "runner::fanout::concurrent::execute",
            why: "runner::fanout::concurrent::execute: semaphore acquisition and futures scheduling combine admission with execution; exposing the pure model transition requires separating scheduling from effects.",
        }),
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "inputOrderedOutcomes",
        kind: AdapterKind::Direct {
            call: input_ordered,
        },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "admitExternal",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-runner",
            item: "runner::fanout::external::admit_callee_with_pin",
            why: "runner::fanout::external::admit_callee_with_pin: resolver admission and pin validation are coupled; exposing the model decision requires separating resolver access from the decision.",
        }),
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "externalEffects",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-runner",
            item: "noko_runner::runner::fanout::external::admit_callee_with_pin",
            why: "noko_runner::runner::fanout::external::admit_callee_with_pin and runner::fanout::concurrent::execute perform admission and execution; the model’s standalone effect count was not found in production. A hook would require implementing or extracting a corresponding observable transition.",
        }),
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "receiptFailure",
        kind: AdapterKind::Relational {
            call: receipt_failure,
            relation: projected_delivery,
            why: "Receipt failure is observed through dependencies::blocked for a dependent branch.",
        },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "settle",
        kind: AdapterKind::Direct { call: settle },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "settleExternal",
        kind: AdapterKind::Direct { call: settle },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "resumeExternal",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-runner",
            item: "runner::fanout::external_nested::admit_descendants and runner::execution::WorkflowRunner::run_validated_snapshot",
            why: "runner::fanout::external_nested::admit_descendants and runner::execution::WorkflowRunner::run_validated_snapshot: recovery uses persisted state and dispatch; extracting the model transition requires separating store and dispatch effects.",
        }),
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "itemBranches",
        kind: AdapterKind::Direct {
            call: item_branches,
        },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "dependencyWave",
        kind: AdapterKind::Direct {
            call: dependency_wave,
        },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "ready",
        kind: AdapterKind::Direct { call: ready },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "blocked",
        kind: AdapterKind::Direct { call: blocked },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "phaseRank",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "advancePhase",
        }),
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "advancePhase",
        kind: AdapterKind::KnownDivergence {
            call: advance_phase,
            relation: backward_relation,
            finding: "P9-DIV-CORE-A-01: backward phase requests return the current phase in Rust and none in Lean",
            applies: backward,
        },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "canRunChildEffect",
        kind: AdapterKind::Direct {
            call: can_run_child,
        },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "reserve",
        kind: AdapterKind::Direct {
            call: reserve_journal,
        },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "deliverParent",
        kind: AdapterKind::Relational {
            call: deliver_parent,
            relation: projected_delivery,
            why: "Project persisted message delivery and its count onto the prepared model record; Rust additionally advances the journal phase.",
        },
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "externalBranchCallee",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-runner",
            item: "noko_runner::runner::fanout::external::{resolve_pinned,admit_callee_with_pin}",
            why: "noko_runner::runner::fanout::external::{resolve_pinned,admit_callee_with_pin} compares the pin after resolver access and digest computation; a pure comparison needs extraction from resolver, preflight and driver effects.",
        }),
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "canSettleLocalBoundary",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-store-sqlite",
            item: "noko_store_sqlite::local_fanout_publication::SqliteStore::publish_local",
            why: "noko_store_sqlite::local_fanout_publication::SqliteStore::publish_local combines settlement and transactional publication; exposing a pure boundary transition requires separating the checks from transactional reads and writes.",
        }),
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "waveEligible",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-session",
            item: "noko_store_sqlite::attempt_proof::ClaimedStore::verify_local_fanout_wave and noko_store_sqlite::local_fanout_deps::SqliteStore::verify_local_wave",
            why: "noko_store_sqlite::attempt_proof::ClaimedStore::verify_local_fanout_wave and noko_store_sqlite::local_fanout_deps::SqliteStore::verify_local_wave: Pin, claim and fence checks execute over transaction-bound stored records; a model-only wave predicate requires separating database reads from the admission decision.",
        }),
    },
    AdapterEntry {
        module: "Core.NestedFanout",
        function: "effectiveBudget",
        kind: AdapterKind::Relational {
            call: effective_budget,
            relation: effective_budget_relation,
            why: "Rust saturates budget arithmetic at u64::MAX while the model uses natural numbers",
        },
    },
];
