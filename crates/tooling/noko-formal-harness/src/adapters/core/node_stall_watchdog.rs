use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_runner::stall::{
    decision::{self, StallAction, StallState},
    resume,
};
use noko_session::{ExecutionId, ExecutionStatus, FailureKind, StepExecution};
use noko_workflow::model::{
    NodeId, StepId,
    policy::{ResolvedStallPolicy, StallStrategy, resolve_stall_recovery},
};
use serde_json::{Value, json};

const MODULE: &str = "Core.NodeStallWatchdog";
macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
macro_rules! hook {
    ($name:literal, $item:literal, $why:literal) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Exempt(Exemption::NeedsHook {
                crate_name: "noko-runner",
                item: $item,
                why: $why,
            }),
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    hook!(
        "trace",
        "noko_runner::stall::watchdog::Watchdog::run",
        "noko_runner::stall::watchdog::Watchdog::run combines clock sleeps, cancellation, progress polling, follow-up delivery and nudge state mutation. A pure trace requires extracting and parameterizing the state machine from these asynchronous effects."
    ),
    direct!("reconstructCharge", charge),
    direct!("defaultConfig", default_config),
    direct!("decideStallAction", decide),
    direct!("decideDeliveryFailureAction", delivery),
    hook!(
        "applyAction",
        "noko_runner::stall::watchdog::Watchdog::run",
        "noko_runner::stall::watchdog::Watchdog::run applies StallAction inline to nudge counters, baselines and asynchronous follow-up delivery. A standalone model transition requires separating state mutation and delivery effects."
    ),
];
fn keys(v: &Value, names: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, names)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn get<'a>(v: &'a Value, key: &str) -> Result<&'a Value, AdapterError> {
    v.get(key).ok_or_else(|| AdapterError::Decode(key.into()))
}
fn nat(v: &Value, key: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(get(v, key)?).map_err(|_| AdapterError::Decode(key.into()))
}
fn count(v: &Value, key: &str) -> Result<u32, AdapterError> {
    u32::try_from(nat(v, key)?).map_err(|_| AdapterError::Domain(key.into()))
}
fn boolean(v: &Value, key: &str) -> Result<bool, AdapterError> {
    get(v, key)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn string<'a>(v: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    get(v, key)?
        .as_str()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn config(v: &Value) -> Result<ResolvedStallPolicy, AdapterError> {
    keys(
        v,
        &[
            "enabled",
            "checkIntervalSeconds",
            "stallThresholdSeconds",
            "nudgeGraceSeconds",
            "strategy",
            "maxNudges",
            "maxHandoverRestarts",
        ],
    )?;
    let mut c = resolve_stall_recovery(None, None, None, None);
    c.enabled = boolean(v, "enabled")?;
    c.check_interval_seconds = nat(v, "checkIntervalSeconds")?;
    c.stall_threshold_seconds = nat(v, "stallThresholdSeconds")?;
    c.nudge_grace_seconds = nat(v, "nudgeGraceSeconds")?;
    c.strategy = match string(v, "strategy")? {
        "nudge" => StallStrategy::Nudge,
        "rerun" => StallStrategy::Rerun,
        _ => return Err(AdapterError::Decode("strategy".into())),
    };
    c.max_nudges = count(v, "maxNudges")?;
    c.max_handover_restarts = count(v, "maxHandoverRestarts")?;
    Ok(c)
}
fn state(v: &Value) -> Result<StallState, AdapterError> {
    keys(
        v,
        &[
            "idleSeconds",
            "idleSinceLastNudgeSeconds",
            "consecutiveNudges",
            "handoverRestarts",
            "supportsFollowUp",
            "progressSinceLastNudge",
            "sessionMode",
            "restartPrompt",
        ],
    )?;
    if !["reuse", "fresh"].contains(&string(v, "sessionMode")?)
        || !["original", "handoverSynthesized"].contains(&string(v, "restartPrompt")?)
    {
        return Err(AdapterError::Decode("state variant".into()));
    }
    Ok(StallState {
        idle_seconds: nat(v, "idleSeconds")?,
        idle_since_last_nudge_seconds: nat(v, "idleSinceLastNudgeSeconds")?,
        consecutive_nudges: count(v, "consecutiveNudges")?,
        handover_restarts: count(v, "handoverRestarts")?,
        supports_follow_up: boolean(v, "supportsFollowUp")?,
        progress_since_last_nudge: boolean(v, "progressSinceLastNudge")?,
    })
}
fn action(a: StallAction) -> Value {
    json!(match a {
        StallAction::None => "none",
        StallAction::ResetNudges => "resetNudges",
        StallAction::Nudge => "nudge",
        StallAction::Rerun => "rerun",
        StallAction::HandoverRestart => "handoverRestart",
        StallAction::FailStalled => "failStalled",
    })
}
fn decide(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["cfg", "st"])?;
    Ok(action(decision::decide_stall_action(
        &config(get(v, "cfg")?)?,
        &state(get(v, "st")?)?,
    )))
}
fn delivery(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["cfg", "st", "progressedDuringSend"])?;
    Ok(action(decision::decide_delivery_failure_action(
        &config(get(v, "cfg")?)?,
        &state(get(v, "st")?)?,
        boolean(v, "progressedDuringSend")?,
    )))
}
fn default_config(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &[])?;
    let c = resolve_stall_recovery(None, None, None, None);
    let strategy = match c.strategy {
        StallStrategy::Nudge => "nudge",
        StallStrategy::Rerun => "rerun",
    };
    Ok(
        json!({"enabled":c.enabled,"checkIntervalSeconds":c.check_interval_seconds.to_string(),"stallThresholdSeconds":c.stall_threshold_seconds.to_string(),"nudgeGraceSeconds":c.nudge_grace_seconds.to_string(),"strategy":strategy,"maxNudges":c.max_nudges.to_string(),"maxHandoverRestarts":c.max_handover_restarts.to_string()}),
    )
}
fn charge(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["a"])?;
    let markers = get(v, "a")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("a".into()))?;
    let step = StepId::new("step").map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut executions = Vec::new();
    for (index, marker) in markers.iter().enumerate() {
        let marker = marker
            .as_str()
            .ok_or_else(|| AdapterError::Decode("marker".into()))?;
        if marker == "completed" && index != 0 {
            return Err(AdapterError::Domain(
                "completed must be the first marker: Rust counts only the active trailing slice"
                    .into(),
            ));
        }
        let (status, kind, reason) = match marker {
            "settledRerun" => (
                ExecutionStatus::Failed,
                Some(FailureKind::Stalled),
                Some("stall_recovery:rerun:restart=1".to_owned()),
            ),
            "settledHandover" => (
                ExecutionStatus::Failed,
                Some(FailureKind::Stalled),
                Some("stall_recovery:handover:restart=1:nudges=1".to_owned()),
            ),
            "unacceptedRunning" => (ExecutionStatus::Running, None, None),
            "completed" => (ExecutionStatus::Completed, None, None),
            "otherFailed" => (
                ExecutionStatus::Failed,
                Some(FailureKind::AdapterFailure),
                None,
            ),
            _ => return Err(AdapterError::Decode("marker".into())),
        };
        executions.push(StepExecution {
            execution_id: ExecutionId::new(format!("exec-{index}"))
                .map_err(|e| AdapterError::Rust(e.to_string()))?,
            step_id: step.clone(),
            node_id: NodeId::new("node").map_err(|e| AdapterError::Rust(e.to_string()))?,
            attempt: 1,
            status,
            failure_kind: kind,
            failure_reason: reason,
            input_snapshot: json!({}),
            accepted_output: None,
            output_digest: None,
            started_at: chrono::DateTime::UNIX_EPOCH,
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        });
    }
    Ok(json!(
        resume::reconstruct_charge(&executions, &step).to_string()
    ))
}
