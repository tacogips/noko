use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_acp::{
    client::V2TurnTracker,
    server::{
        NegotiationPhase, NegotiationResult, select_version,
        turn::{Submission, TurnCoordinator},
    },
    types::shared::{
        PermissionOption, PermissionOptionKind, PermissionOutcome, ToolCallStatus,
        advance_tool_call, settle_open_tool_calls, validate_permission_choice,
    },
};
use serde_json::{Value, json};

macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: "Protocol.AcpStateMachine",
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! helper {
    ($name:literal, $by:literal) => {
        entry!(
            $name,
            AdapterKind::Exempt(Exemption::ModelHelper { covered_by: $by })
        )
    };
}
macro_rules! relational {
    ($name:literal, $call:ident, $why:literal) => {
        entry!(
            $name,
            AdapterKind::Relational {
                call: $call,
                relation: same_value,
                why: $why
            }
        )
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!("submitPrompt", AdapterKind::Direct { call: submit }),
    entry!(
        "cancelBeforeInsert",
        AdapterKind::Relational {
            call: cancel_before,
            relation: same_value,
            why: "Replay reachable submissions and verify the complete resulting state through public coordinator operations"
        }
    ),
    entry!(
        "cancelAfterInsert",
        AdapterKind::KnownDivergence {
            call: cancel_after,
            relation: cancelled_outcome_divergence,
            finding: "P9-DIV-AP-B-01: the public cancel-after-insert API accepts only an inserted message ID, not a cancelled outcome",
            applies: cancelled_outcome,
        }
    ),
    entry!(
        "handleSessionCancel",
        AdapterKind::Relational {
            call: cancel_session,
            relation: same_value,
            why: "Replay reachable submissions and verify the complete resulting state through public coordinator operations"
        }
    ),
    entry!(
        "dequeueAtIdle",
        AdapterKind::Relational {
            call: dequeue,
            relation: same_value,
            why: "Replay reachable submissions and verify the complete resulting state; the adapter invokes dequeue only at the idle boundary"
        }
    ),
    relational!(
        "selectVersion",
        version,
        "Lean naturals are restricted to the Rust u16 version domain"
    ),
    relational!(
        "handleServerRequest",
        server_request,
        "Translate negotiation phases and outcomes to Lean tagged objects"
    ),
    entry!(
        "allocId",
        AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-acp",
            item: "noko_acp::conn::Conn::call_with_admission_cancel",
            why: "noko_acp::conn::Conn::call_with_admission_cancel: ID allocation and pending-map insertion occur under a mutex while queuing asynchronous requests; exposing a model-controlled allocation step requires separating state mutation from transport and request lifecycle."
        })
    ),
    entry!(
        "cancelInFlight",
        AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-acp",
            item: "noko_acp::conn::read_loop",
            why: "noko_acp::conn::read_loop: Inbound cancellation accesses a mutex-protected in-flight map and signals live cancellation tokens; a symbolic state transition requires separating token effects and transport reads."
        })
    ),
    entry!(
        "emitOnce",
        AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-acp",
            item: "noko_acp::conn::read_loop",
            why: "noko_acp::conn::read_loop: Response emission removes in-flight state and writes through the live connection; a model-controlled transition requires separating map mutation and transport effects."
        })
    ),
    helper!("stepTracker", "isFinished"),
    relational!(
        "isFinished",
        finished,
        "Replay accepted and idle events into the client tracker"
    ),
    relational!(
        "validatePermissionChoice",
        permission,
        "Project the Rust selected outcome to the Lean optional identifier"
    ),
    helper!("ToolCallRank", "advanceToolCall"),
    relational!(
        "advanceToolCall",
        advance,
        "Translate the Lean status tags to Rust status values"
    ),
    relational!(
        "settleOpenToolCalls",
        settle,
        "Project the mutated status slice to a pure list"
    ),
];
fn same_value(_: &Value, lean: &Value, rust: &Value) -> bool {
    lean == rust
}
fn decode(s: &str) -> AdapterError {
    AdapterError::Decode(s.into())
}
fn field<'a>(v: &'a Value, name: &str) -> Result<&'a Value, AdapterError> {
    v.get(name).ok_or_else(|| decode(name))
}
fn version(v: &Value) -> Result<Value, AdapterError> {
    let number = |x: &Value| -> Result<u16, AdapterError> {
        crate::canon::decode_u64(x)
            .map_err(|_| decode("version"))?
            .try_into()
            .map_err(|_| decode("version exceeds u16"))
    };
    let hosted = field(v, "hosted")?
        .as_array()
        .ok_or_else(|| decode("hosted"))?
        .iter()
        .map(number)
        .collect::<Result<Vec<_>, _>>()?;
    let requested = number(field(v, "requested")?)?;
    Ok(json!(
        select_version(&hosted, requested).map(|x| x.to_string())
    ))
}
fn status(v: &Value) -> Result<ToolCallStatus, AdapterError> {
    Ok(
        match field(v, "kind")?.as_str().ok_or_else(|| decode("status"))? {
            "pending" => ToolCallStatus::Pending,
            "inProgress" => ToolCallStatus::InProgress,
            "paused" => ToolCallStatus::Paused,
            "completed" => ToolCallStatus::Completed,
            "failed" => ToolCallStatus::Failed,
            "cancelled" => ToolCallStatus::Cancelled,
            _ => return Err(decode("status")),
        },
    )
}
fn status_value(s: ToolCallStatus) -> Value {
    let kind = match s {
        ToolCallStatus::Pending => "pending",
        ToolCallStatus::InProgress => "inProgress",
        ToolCallStatus::Paused => "paused",
        ToolCallStatus::Completed => "completed",
        ToolCallStatus::Failed => "failed",
        ToolCallStatus::Cancelled => "cancelled",
        ToolCallStatus::Other(_) => unreachable!(),
    };
    json!({"kind":kind,"fields":{}})
}
fn advance(v: &Value) -> Result<Value, AdapterError> {
    Ok(status_value(advance_tool_call(
        status(field(v, "old")?)?,
        status(field(v, "next")?)?,
    )))
}
fn settle(v: &Value) -> Result<Value, AdapterError> {
    let mut calls = field(v, "calls")?
        .as_array()
        .ok_or_else(|| decode("calls"))?
        .iter()
        .map(status)
        .collect::<Result<Vec<_>, _>>()?;
    let success = field(v, "success")?
        .as_bool()
        .ok_or_else(|| decode("success"))?;
    settle_open_tool_calls(&mut calls, success);
    Ok(Value::Array(calls.into_iter().map(status_value).collect()))
}
fn permission(v: &Value) -> Result<Value, AdapterError> {
    let p = field(v, "p")?;
    let offered = field(p, "offered")?
        .as_array()
        .ok_or_else(|| decode("offered"))?
        .iter()
        .map(|x| {
            let id = x.as_str().ok_or_else(|| decode("option"))?.to_owned();
            Ok(PermissionOption {
                option_id: id.clone(),
                name: id,
                kind: PermissionOptionKind::AllowOnce,
            })
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    let selected = field(p, "selected")?;
    let cancelled = field(p, "isCancelled")?
        .as_bool()
        .ok_or_else(|| decode("cancelled"))?;
    let outcome = if cancelled || selected.is_null() {
        PermissionOutcome::Cancelled
    } else {
        PermissionOutcome::Selected {
            option_id: selected
                .as_str()
                .ok_or_else(|| decode("selected"))?
                .to_owned(),
        }
    };
    Ok(match validate_permission_choice(&offered, outcome) {
        PermissionOutcome::Selected { option_id } => json!(option_id),
        _ => Value::Null,
    })
}
fn finished(v: &Value) -> Result<Value, AdapterError> {
    let t = field(v, "t")?;
    let accepted = field(t, "accepted")?
        .as_bool()
        .ok_or_else(|| decode("accepted"))?;
    let active = field(t, "sawActive")?
        .as_bool()
        .ok_or_else(|| decode("sawActive"))?;
    let idle = field(t, "finalIdle")?;
    let mut tracker = V2TurnTracker::default();
    if active {
        tracker.observe("running", Value::Null);
    }
    if accepted {
        tracker.accept();
    }
    if !idle.is_null() && !accepted && !active {
        return Err(AdapterError::Domain("unreachable tracker state".into()));
    }
    if !idle.is_null() {
        tracker.observe("idle", idle.clone());
    }
    Ok(json!(tracker.is_finished()))
}

// Inspect the private coordinator through its public deduplication, cancellation,
// and dequeue operations. The probe is performed only after the target operation.
fn observed_state(mut c: TurnCoordinator, state: Value) -> Result<Value, AdapterError> {
    let fail = || AdapterError::Domain("coordinator state observation mismatch".into());
    if c.interrupt_requested()
        != field(&state, "interruptRequested")?
            .as_bool()
            .ok_or_else(fail)?
    {
        return Err(fail());
    }
    for (field_name, held) in [("idempotency", false), ("heldPrompts", true)] {
        for pair in field(&state, field_name)?.as_array().ok_or_else(fail)? {
            let key = pair.get(0).and_then(Value::as_str).ok_or_else(fail)?;
            let id = crate::canon::decode_u64(pair.get(1).ok_or_else(fail)?).map_err(|_| fail())?;
            let result = c.submit_prompt(Some(key)).map_err(|_| fail())?;
            if result
                != if held {
                    Submission::Held(id)
                } else {
                    Submission::Inserted(id)
                }
            {
                return Err(fail());
            }
        }
    }
    let mut probe = String::from("__noko_state_probe__");
    while ["idempotency", "heldPrompts"].iter().any(|name| {
        state[*name]
            .as_array()
            .is_some_and(|pairs| pairs.iter().any(|p| p[0] == probe))
    }) {
        probe.push('_');
    }
    let next = crate::canon::decode_u64(field(&state, "nextId")?).map_err(|_| fail())?;
    let result = c.submit_prompt(Some(&probe)).map_err(|_| fail())?;
    let phase = state["phase"]["kind"].as_str().ok_or_else(fail)?;
    match (phase, result) {
        ("running", Submission::Held(id)) if id == next => {
            if !c.cancel_before_insert(id) {
                return Err(fail());
            }
        }
        ("idle", Submission::Inserted(id)) if id == next => {}
        _ => return Err(fail()),
    }
    for pair in state["heldPrompts"].as_array().ok_or_else(fail)? {
        let id = crate::canon::decode_u64(&pair[1]).map_err(|_| fail())?;
        if c.dequeue_at_idle() != Some(id) {
            return Err(fail());
        }
    }
    if c.dequeue_at_idle().is_some() {
        return Err(fail());
    }
    Ok(state)
}
fn coordinator(v: &Value) -> Result<TurnCoordinator, AdapterError> {
    let s = field(v, "s")?;
    let mut coordinator = TurnCoordinator::default();
    let entries = field(s, "idempotency")?
        .as_array()
        .ok_or_else(|| decode("idempotency"))?;
    let held = field(s, "heldPrompts")?
        .as_array()
        .ok_or_else(|| decode("heldPrompts"))?;
    let phase = s["phase"]["kind"].as_str().ok_or_else(|| decode("phase"))?;
    if phase == "idle" && !held.is_empty() {
        return Err(AdapterError::Domain(
            "idle coordinator cannot contain held prompts".into(),
        ));
    }
    let inserted = field(s, "inserted")?
        .as_array()
        .ok_or_else(|| decode("inserted"))?;
    let interrupt = field(s, "interruptRequested")?
        .as_bool()
        .ok_or_else(|| decode("interruptRequested"))?;
    let fail =
        || AdapterError::Domain("session cannot be reconstructed by coordinator replay".into());
    let next = crate::canon::decode_u64(field(s, "nextId")?).map_err(|_| fail())?;
    let anonymous = entries.is_empty() && inserted.is_empty() && next == (held.len() + 1) as u64;
    if entries.len() != inserted.len()
        || (phase == "running" && entries.is_empty() && !anonymous)
        || (phase != "running" && interrupt)
        || next != (entries.len() + held.len() + usize::from(anonymous)) as u64
    {
        return Err(fail());
    }
    if anonymous
        && coordinator
            .submit_prompt(None)
            .map_err(|e| AdapterError::Rust(e.code.to_string()))?
            != Submission::Inserted(0)
    {
        return Err(fail());
    }
    for (id, pair) in entries.iter().rev().enumerate() {
        if pair.get(1) != Some(&json!(id.to_string()))
            || inserted.get(id) != Some(&json!(id.to_string()))
        {
            return Err(fail());
        }
        if id > 0 {
            coordinator.dequeue_at_idle();
        }
        let key = pair.get(0).and_then(Value::as_str).ok_or_else(fail)?;
        if coordinator
            .submit_prompt(Some(key))
            .map_err(|e| AdapterError::Rust(e.code.to_string()))?
            != Submission::Inserted(id as u64)
        {
            return Err(fail());
        }
    }
    if interrupt {
        coordinator.handle_session_cancel();
    }
    for (offset, pair) in held.iter().enumerate() {
        let id = entries.len() + offset + usize::from(anonymous);
        let key = pair.get(0).and_then(Value::as_str).ok_or_else(fail)?;
        if pair.get(1) != Some(&json!(id.to_string()))
            || coordinator
                .submit_prompt(Some(key))
                .map_err(|e| AdapterError::Rust(e.code.to_string()))?
                != Submission::Held(id as u64)
        {
            return Err(fail());
        }
    }
    if held.is_empty() && matches!(phase, "idle" | "closed" | "deleted") {
        coordinator.dequeue_at_idle();
    }
    if matches!(phase, "closed" | "deleted") {
        coordinator.close();
    }
    Ok(coordinator)
}
fn submit(v: &Value) -> Result<Value, AdapterError> {
    let mut c = coordinator(v)?;
    let key = field(v, "key")?.as_str().ok_or_else(|| decode("key"))?;
    let submission = match c.submit_prompt(Some(key)) {
        Ok(submission) => submission,
        Err(e) if e.code == -32600 => {
            return Ok(json!([field(v, "s")?, {"kind":"rejected","fields":{}}]));
        }
        Err(e) => return Err(AdapterError::Rust(e.code.to_string())),
    };
    let mut state = field(v, "s")?.clone();
    let result = match submission {
        Submission::Inserted(id) => {
            if !state["idempotency"]
                .as_array()
                .is_some_and(|pairs| pairs.iter().any(|p| p[0] == key))
            {
                state["phase"] = json!({"kind":"running","fields":{}});
                state["inserted"]
                    .as_array_mut()
                    .ok_or_else(|| decode("inserted"))?
                    .push(json!(id.to_string()));
                state["idempotency"]
                    .as_array_mut()
                    .ok_or_else(|| decode("idempotency"))?
                    .insert(0, json!([key, id.to_string()]));
                state["nextId"] = json!((id + 1).to_string());
            }
            json!({"kind":"settled","fields":{"outcome":{"kind":"inserted","fields":{"msgId":id.to_string()}}}})
        }
        Submission::Held(id) => {
            if !state["heldPrompts"]
                .as_array()
                .is_some_and(|pairs| pairs.iter().any(|p| p[0] == key))
            {
                state["heldPrompts"]
                    .as_array_mut()
                    .ok_or_else(|| decode("heldPrompts"))?
                    .push(json!([key, id.to_string()]));
                state["nextId"] = json!((id + 1).to_string());
            }
            json!({"kind":"held","fields":{"id":id.to_string()}})
        }
    };
    Ok(json!([observed_state(c, state)?, result]))
}
fn cancel_before(v: &Value) -> Result<Value, AdapterError> {
    let mut c = coordinator(v)?;
    let id = crate::canon::decode_u64(field(v, "id")?).map_err(|_| decode("id"))?;
    let cancelled = c.cancel_before_insert(id);
    let mut state = field(v, "s")?.clone();
    if cancelled {
        state["heldPrompts"]
            .as_array_mut()
            .ok_or_else(|| decode("heldPrompts"))?
            .retain(|p| crate::canon::decode_u64(&p[1]).ok() != Some(id));
    }
    Ok(json!([
        observed_state(c, state)?,
        if cancelled {
            json!(["-32800"])
        } else {
            json!([])
        }
    ]))
}

fn cancelled_outcome(v: &Value) -> bool {
    v.get("settled")
        .and_then(|x| x.get("kind"))
        .and_then(Value::as_str)
        == Some("cancelled")
}
fn cancelled_outcome_divergence(v: &Value, rust: &Value, lean: &Value) -> bool {
    lean == &json!([v["s"], v["settled"]])
        && rust == &json!([v["s"], {"kind":"inserted","fields":{"msgId":"0"}}])
}
fn cancel_after(v: &Value) -> Result<Value, AdapterError> {
    let settled = field(v, "settled")?;
    let id = if cancelled_outcome(v) {
        0
    } else {
        crate::canon::decode_u64(field(field(settled, "fields")?, "msgId")?)
            .map_err(|_| decode("msgId"))?
    };
    let Submission::Inserted(id) = TurnCoordinator::cancel_after_insert(id) else {
        return Err(decode("submission"));
    };
    Ok(json!([field(v, "s")?, {"kind":"inserted","fields":{"msgId":id.to_string()}}]))
}

fn cancel_session(v: &Value) -> Result<Value, AdapterError> {
    let mut c = coordinator(v)?;
    let withdrawn = c.handle_session_cancel();
    let mut state = field(v, "s")?.clone();
    state["heldPrompts"] = json!([]);
    state["interruptRequested"] = json!(c.interrupt_requested());
    Ok(json!([
        observed_state(c, state)?,
        vec!["-32800"; withdrawn.len()]
    ]))
}
fn dequeue(v: &Value) -> Result<Value, AdapterError> {
    let mut c = coordinator(v)?;
    let result = if v["s"]["phase"]["kind"] == "idle" {
        c.dequeue_at_idle()
    } else {
        None
    };
    let mut state = field(v, "s")?.clone();
    if let Some(id) = result {
        let pair = state["heldPrompts"]
            .as_array_mut()
            .ok_or_else(|| decode("heldPrompts"))?
            .remove(0);
        state["phase"] = json!({"kind":"running","fields":{}});
        state["inserted"]
            .as_array_mut()
            .ok_or_else(|| decode("inserted"))?
            .push(json!(id.to_string()));
        state["idempotency"]
            .as_array_mut()
            .ok_or_else(|| decode("idempotency"))?
            .insert(0, pair);
    }
    Ok(json!([
        observed_state(c, state)?,
        result.map(|id| id.to_string())
    ]))
}

fn server_request(v: &Value) -> Result<Value, AdapterError> {
    let number = |x: &Value| -> Result<u16, AdapterError> {
        crate::canon::decode_u64(x)
            .map_err(|_| decode("version"))?
            .try_into()
            .map_err(|_| decode("version exceeds u16"))
    };
    let hosted = field(v, "hosted")?
        .as_array()
        .ok_or_else(|| decode("hosted"))?
        .iter()
        .map(number)
        .collect::<Result<Vec<_>, _>>()?;
    let p = field(v, "phase")?;
    let fields = field(p, "fields")?;
    let mut phase = match field(p, "kind")?.as_str() {
        Some("uninitialized") => NegotiationPhase::Uninitialized,
        Some("initialized") => NegotiationPhase::Initialized(number(field(fields, "v")?)?),
        Some("locked") => NegotiationPhase::Locked(number(field(fields, "v")?)?),
        _ => return Err(decode("phase")),
    };
    let input = field(v, "input")?;
    let result = match field(input, "kind")?.as_str() {
        Some("request") => phase.request(),
        Some("notification") => phase.notification(),
        Some("initialize") => phase.initialize(
            &hosted,
            crate::canon::decode_u64(field(field(input, "fields")?, "requested")?)
                .map_err(|_| decode("requested"))?,
        ),
        _ => return Err(decode("input")),
    };
    let tag = |kind: &str, fields: Value| json!({"kind":kind,"fields":fields});
    let p = match phase {
        NegotiationPhase::Uninitialized => tag("uninitialized", json!({})),
        NegotiationPhase::Initialized(v) => tag("initialized", json!({"v":v.to_string()})),
        NegotiationPhase::Locked(v) => tag("locked", json!({"v":v.to_string()})),
    };
    let result = match result {
        NegotiationResult::Ignored => tag("ignored", json!({})),
        NegotiationResult::Accepted(v) => tag("accepted", json!({"v":v.to_string()})),
        NegotiationResult::Dispatched(v) => tag("dispatched", json!({"v":v.to_string()})),
        NegotiationResult::Error(code) => tag("error", json!({"code":code.to_string()})),
    };
    Ok(json!([p, result]))
}
