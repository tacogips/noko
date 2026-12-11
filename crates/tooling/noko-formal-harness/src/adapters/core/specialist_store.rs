//! Specialist routing and monitor decisions.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_specialist::{monitor, router};
use serde_json::{Value, json};

fn tag(v: &Value) -> Result<&str, AdapterError> {
    v.get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("missing kind".into()))
}
fn launch_rank(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["_a"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let value = &args["_a"];
    crate::canon::exact_keys(value, &["kind", "fields"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    crate::canon::exact_keys(&value["fields"], &[])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    use noko_specialist::dispatch::LaunchPhase;
    let phase = match tag(value)? {
        "preflighted" => LaunchPhase::Preflighted,
        "launchAuthorized" => LaunchPhase::LaunchAuthorized,
        "monitorBound" => LaunchPhase::MonitorBound,
        "nodeStarted" => LaunchPhase::NodeStarted,
        _ => return Err(AdapterError::Decode("invalid launch phase".into())),
    };
    Ok(json!(
        noko_specialist::formal_hooks::launch_rank(phase).to_string()
    ))
}
fn strings(v: &Value) -> Result<Vec<String>, AdapterError> {
    v.as_array()
        .ok_or_else(|| AdapterError::Decode("expected list".into()))?
        .iter()
        .map(|x| {
            x.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode("expected string".into()))
        })
        .collect()
}
fn settle(args: &Value) -> Result<Value, AdapterError> {
    let route = match tag(&args["route"])? {
        "work" => router::Route::Work,
        "status" => router::Route::Status,
        "cancel" => router::Route::Cancel,
        _ => return Err(AdapterError::Decode("invalid route".into())),
    };
    let decisions = args["ds"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("expected decisions".into()))?
        .iter()
        .map(|d| {
            let kind = match tag(&d["kind"])? {
                "status" => router::DecisionKind::Status,
                "claim" => router::DecisionKind::Claim,
                "clarify" => router::DecisionKind::Clarify,
                "decline" => router::DecisionKind::Decline,
                _ => return Err(AdapterError::Decode("invalid decision".into())),
            };
            Ok(router::SpecialistDecision {
                specialist_id: d["specialistId"]
                    .as_str()
                    .ok_or_else(|| AdapterError::Decode("invalid specialist id".into()))?
                    .to_owned(),
                kind,
                reason: String::new(),
            })
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    let result = router::settle(
        route,
        &decisions,
        &strings(&args["eligible"])?,
        &strings(&args["priority"])?,
    );
    Ok(match result {
        router::RoutingOutcome::Status => json!({"kind":"status","fields":{}}),
        router::RoutingOutcome::RoutingClarification => {
            json!({"kind":"routingClarification","fields":{}})
        }
        router::RoutingOutcome::NewWork(owner) => {
            json!({"kind":"newWork","fields":{"owner":owner}})
        }
        router::RoutingOutcome::NeedsClarification => {
            json!({"kind":"needsClarification","fields":{}})
        }
        router::RoutingOutcome::Unclaimed => json!({"kind":"unclaimed","fields":{}}),
    })
}
fn monitor_poll(args: &Value) -> Result<Value, AdapterError> {
    let boolean = |key| {
        args[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(format!("invalid {key}")))
    };
    let kind = match monitor::decide_monitor_poll(
        boolean("isCancelRequested")?,
        boolean("tokenMatches")?,
        true,
    ) {
        monitor::MonitorDecision::Cancel => "cancel",
        monitor::MonitorDecision::Proceed => "proceed",
        monitor::MonitorDecision::Reject => "reject",
        monitor::MonitorDecision::AwaitingBinding => {
            return Err(AdapterError::Rust("bound monitor awaiting binding".into()));
        }
    };
    Ok(json!({"kind":kind,"fields":{}}))
}
macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: "Core.SpecialistStore",
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! helper {
    ($name:literal, $covered:literal) => {
        entry!(
            $name,
            AdapterKind::Exempt(Exemption::ModelHelper {
                covered_by: $covered
            })
        )
    };
}
macro_rules! hook {
    ($name:literal, $item:literal, $reason:expr) => {
        entry!(
            $name,
            AdapterKind::Exempt(Exemption::NeedsHook {
                crate_name: "noko-specialist",
                item: $item,
                why: $reason
            })
        )
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    helper!("priorityRank", "settle"),
    helper!("betterClaimant", "settle"),
    helper!("hasDecision", "settle"),
    entry!("settle", AdapterKind::Direct { call: settle }),
    hook!(
        "mutateTask",
        "noko_specialist::store::transition_tx",
        "noko_specialist::store::transition_tx reads task version and state, matches the transition inline, then updates SQL rows; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    hook!(
        "ownerActiveCount",
        "noko_specialist::store::claim_tx",
        "noko_specialist::store::claim_tx counts active owner rows in SQL and performs a version-fenced update; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    hook!(
        "assignTask",
        "noko_specialist::store::claim_tx",
        "noko_specialist::store::claim_tx counts active owner rows in SQL and performs a version-fenced update; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    entry!("launchRank", AdapterKind::Direct { call: launch_rank }),
    hook!(
        "advanceLaunchPhase",
        "noko_specialist::dispatch::advance_launch_phase_tx",
        "noko_specialist::dispatch::advance_launch_phase_tx reads the launch phase, compares ranks and updates SQL rows; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    hook!(
        "canRelaunch",
        "noko_specialist::dispatch::reopen_unstarted_tx",
        "noko_specialist::dispatch::reopen_unstarted_tx reads SQL state and a runtime snapshot and updates and deletes rows; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    hook!(
        "selectHeadOfLine",
        "noko_specialist::delivery::select_outbox_head_tx",
        "noko_specialist::delivery::select_outbox_head_tx selects the ordered head and evaluates retry predicates using SQL; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    hook!(
        "completeDelivery",
        "noko_specialist::delivery::complete_delivery_tx",
        "noko_specialist::delivery::complete_delivery_tx reads and updates delivery state in SQL; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    hook!(
        "fenceStaleDelivering",
        "noko_specialist::delivery::fence_stale_delivering_tx",
        "noko_specialist::delivery::fence_stale_delivering_tx fences delivery state through SQL mutations; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    hook!(
        "canAutoRetry",
        "noko_specialist::delivery::select_outbox_head_tx",
        "noko_specialist::delivery::select_outbox_head_tx selects the ordered head and evaluates retry predicates using SQL; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    hook!(
        "takeoverLease",
        "noko_specialist::lease::acquire_lease_tx",
        "noko_specialist::lease::acquire_lease_tx checks and mutates lease state in SQL; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    hook!(
        "renewLease",
        "noko_specialist::lease::renew_lease_tx",
        "noko_specialist::lease::renew_lease_tx checks and mutates lease state in SQL; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    hook!(
        "releaseLease",
        "noko_specialist::lease::release_lease_tx",
        "noko_specialist::lease::release_lease_tx checks and mutates lease state in SQL; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
    entry!(
        "decideMonitorPoll",
        AdapterKind::Direct { call: monitor_poll }
    ),
    hook!(
        "clampBackoff",
        "noko_specialist::delivery::fail_delivery_tx",
        "noko_specialist::delivery::fail_delivery_tx clamps seconds inline before updating SQL delivery state; a pure modeled transition requires extracting the decision from transactional state and effects."
    ),
];
