//! Inputs to the stall recovery decision and charge adapters.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn decision_case(n: u16, delivery: bool) -> Value {
    let enabled = n & 1 != 0;
    let cfg = json!({"enabled":enabled,"checkIntervalSeconds":"30","stallThresholdSeconds":"180","nudgeGraceSeconds":"90","strategy":if n & 2 != 0 {"nudge"} else {"rerun"},"maxNudges":((n >> 2) % 4).to_string(),"maxHandoverRestarts":((n >> 4) % 4).to_string()});
    let st = json!({"idleSeconds": ([0,179,180,181][usize::from((n >> 6) % 4)]).to_string(),"idleSinceLastNudgeSeconds": ([0,89,90,91][usize::from((n >> 8) % 4)]).to_string(),"consecutiveNudges":((n >> 10) % 4).to_string(),"handoverRestarts":((n >> 12) % 4).to_string(),"supportsFollowUp": n & 16384 != 0,"progressSinceLastNudge":n & 32768 != 0,"sessionMode":"reuse","restartPrompt":"original"});
    if delivery {
        json!({"cfg":cfg,"st":st,"progressedDuringSend":n & 64 != 0})
    } else {
        json!({"cfg":cfg,"st":st})
    }
}
fn charge_case(n: u16) -> Value {
    let choices = [
        "settledRerun",
        "settledHandover",
        "unacceptedRunning",
        "otherFailed",
    ];
    let len = usize::from(n % 7);
    let mut markers = Vec::new();
    if n & 8 != 0 {
        markers.push("completed");
    }
    for i in 0..len {
        markers.push(choices[usize::from((n >> (i * 2)) & 3)]);
    }
    json!({"a":markers})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "defaultConfig" => vec![json!({})],
        "decideStallAction" => {
            let mut cases: Vec<_> = (0u16..256)
                .map(|n| decision_case(n.wrapping_mul(40503).wrapping_add(12345), false))
                .collect();
            for n in 0..40 {
                let mut v = decision_case(1, false);
                v["cfg"]["stallThresholdSeconds"] = json!(n.to_string());
                v["cfg"]["maxHandoverRestarts"] = json!("3");
                v["st"]["idleSeconds"] = json!("180");
                cases.push(v);
            }
            cases
        }
        "decideDeliveryFailureAction" => (0u16..256)
            .map(|n| decision_case(n.wrapping_mul(40503).wrapping_add(12345), true))
            .collect(),
        "reconstructCharge" => (0..256).map(charge_case).collect(),
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "defaultConfig" => Some(Just(json!({})).boxed()),
        "decideStallAction" => Some(any::<u16>().prop_map(|n| decision_case(n, false)).boxed()),
        "decideDeliveryFailureAction" => {
            Some(any::<u16>().prop_map(|n| decision_case(n, true)).boxed())
        }
        "reconstructCharge" => Some(any::<u16>().prop_map(charge_case).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "defaultConfig").then_some(1)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "defaultConfig").then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.NodeStallWatchdog",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
