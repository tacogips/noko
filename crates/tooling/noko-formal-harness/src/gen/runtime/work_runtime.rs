//! Exhaustive enum domains for Runtime.WorkRuntime.
use proptest::prelude::*;
use serde_json::{Value, json};
fn variant(name: &str) -> Value {
    json!({"kind": name, "fields": {}})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    exhaustive_domain(function).unwrap_or_default()
}
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<Value>> {
    if let Some(domain) = exhaustive_domain(function) {
        return Some(proptest::sample::select(domain).boxed());
    }
    if function == "pendingCancellation" {
        return Some(any::<u16>().prop_map(|n| {
            let id = (n / 4).to_string();
            let cancellations = match n % 4 { 0 | 1 => json!([[id,{"acknowledged":n & 1 == 0}]]), 2 => json!([]), _ => json!([[(n / 4 + 1).to_string(),{"acknowledged":false}]]) };
            json!({"id":id,"s":{"tasks":[],"attempts":[],"leases":[],"cancellations":cancellations,"appliedDecisions":[],"handovers":[]}})
        }).boxed());
    }
    if matches!(function, "noLive" | "singleLive" | "AttemptRec.live") {
        let function = function.to_owned();
        return Some(any::<u16>().prop_map(move |n| {
            let st = ["prepared", "running", "terminal", "reconciled"][(n % 4) as usize];
            let task = (n / 32).to_string();
            let attempt = json!({"taskId":task,"state":variant(st),"phase":variant("reserved")});
            if function == "AttemptRec.live" { return json!({"a":attempt}); }
            let second_task = if n & 4 == 0 { task.clone() } else { format!("{}",n / 32 + 1) };
            let second = json!({"taskId":second_task,"state":variant(if n & 8 == 0 {"running"} else {"terminal"}),"phase":variant("reserved")});
            let attempts = if function == "noLive" { json!([["1",attempt]]) } else { json!([["1",attempt],["2",second]]) };
            let s = json!({"tasks":[],"attempts":attempts,"leases":[],"cancellations":[],"appliedDecisions":[],"handovers":[]});
            if function == "noLive" { json!({"s":s,"taskId":if n & 16 == 0 {task} else {(n / 32 + 2).to_string()}}) } else { json!({"s":s}) }
        }).boxed());
    }
    if function == "heartbeat" {
        return Some(any::<u16>().prop_map(|n| json!({"task":{"state":variant("running"),"fence":(n / 2).to_string()},"fence":(n / 2 + n % 2).to_string()})).boxed());
    }
    if function == "DecisionRec.samePayload" {
        return Some(any::<u32>().prop_map(|n| {
            let payload = (n / 4).to_string();
            let decision = |task: &str, value: &str, result: &str, time: &str| json!({"taskId":task,"kind":variant("start"),"producer":variant("system"),"payload":value,"createdAt":time,"result":variant(result)});
            let a = decision("1", &payload, "running", "1");
            let b = match n % 4 { 0 => decision("1", &payload, "running", "2"), 1 => decision("2", &payload, "running", "1"), 2 => decision("1", "0", "running", "1"), _ => decision("1", &payload, "ready", "1") };
            json!({"a":a,"b":b})
        }).boxed());
    }
    if function != "evaluateCompletion" {
        return None;
    }
    Some(any::<u64>().prop_map(|n| {
        let id = (n / 24).to_string();
        let outcome = ["pending", "accepted", "rejected"][(n % 3) as usize];
        let severity = ["low", "medium", "high", "critical"][(n / 3 % 4) as usize];
        let status = ["open", "resolved", "dismissed"][(n / 12 % 3) as usize];
        let mut gates = vec![json!({"gateId":id,"required":true,"outcome":variant(outcome)})];
        if n & 64 != 0 { gates.push(json!({"gateId":(n / 24 + 1).to_string(),"required":false,"outcome":variant(outcome)})); }
        let findings = if n & 128 == 0 { vec![json!({"gateId":id,"severity":variant(severity),"status":variant(status)})] } else { vec![] };
        json!({"gates":gates,"findings":findings})
    }).boxed())
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|v| v.len())
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    match function {
        "TaskState.isTerminal" => Some(["draft", "ready", "scheduled", "waiting", "running", "verifying", "needsDecision", "succeeded", "failed", "cancelled", "superseded"].into_iter().map(|s| json!({"a":variant(s)})).collect()),
        "FindingRec.blocking" => Some(["low", "medium", "high", "critical"].into_iter().flat_map(|severity| ["open", "resolved", "dismissed"].into_iter().map(move |status| json!({"f":{"gateId":"1","severity":variant(severity),"status":variant(status)}}))).collect()),
        _ => None,
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Runtime.WorkRuntime",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
