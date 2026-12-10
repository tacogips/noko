//! Boundary vectors for pi admission.
use proptest::prelude::*;
use serde_json::{Value, json};
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "opencodePermission" {
        return vec![json!({"granted":false}), json!({"granted":true})];
    }
    if function != "admit" {
        return Vec::new();
    }
    let mut out = Vec::new();
    for launcher in [false, true] {
        for model in ["pi", "provider/allowed", "provider/denied"] {
            for live in [false, true] {
                for credential in [false, true] {
                    for tools in [vec![], vec!["read"], vec!["read", "shell"]] {
                        out.push(json!({"request":{"driver":{"kind":"pi","fields":{}},"launcherVerified":launcher,"model":model,"grantedModels":["provider/allowed"],"liveGrant":live,"credentialPresent":credential,"tools":tools,"approvedTools":["read"]}}));
                    }
                }
            }
        }
    }
    for model in ["opencode", "provider/allowed", "provider/denied"] {
        out.push(json!({"request":{"driver":{"kind":"openCode","fields":{}},"launcherVerified":true,"model":model,"grantedModels":["provider/allowed"],"liveGrant":false,"credentialPresent":false,"tools":[],"approvedTools":[]}}));
    }
    out
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "opencodePermission" => Some(any::<bool>().prop_map(|granted| json!({"granted":granted})).boxed()),
        "admit" => Some((any::<u32>(), any::<bool>(), any::<bool>(), any::<bool>()).prop_map(|(n, granted, live, credential)| {
            let model = format!("provider/model{n}");
            let models = if granted { vec![model.clone()] } else { Vec::new() };
            json!({"request":{"driver":{"kind":"pi","fields":{}},"launcherVerified":true,"model":model,"grantedModels":models,"liveGrant":live,"credentialPresent":credential,"tools":[],"approvedTools":[]}})
        }).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|values| values.len())
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "opencodePermission").then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Agents.AgentRpcAdmission",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
