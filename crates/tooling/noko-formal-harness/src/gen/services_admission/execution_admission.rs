//! Generator definitions for Services.ExecutionAdmission.

/// Boundary arguments for the function.
pub fn boundaries(function: &str) -> Vec<serde_json::Value> {
    use serde_json::json;
    let values = [
        None,
        Some("0"),
        Some("1"),
        Some("2147483647"),
        Some("2147483648"),
    ];
    match function {
        "validInput" => values.into_iter().map(|input| json!({"input":input})).collect(),
        "canonical" => values.into_iter().map(|input| json!({"marker":{"input":input,"trusted":"5"},"maxSteps":null})).collect(),
        "recover" => ["5", "6"].into_iter().map(|w| json!({"trusted":"5","maxSteps":null,"witnessEffective":w,"marker":null,"witness":null,"stored":null})).chain(values.into_iter().map(|input| { let m=json!({"input":input,"trusted":"5"}); let e=input.unwrap_or("5"); json!({"trusted":"5","maxSteps":null,"witnessEffective":e,"marker":m,"witness":m,"stored":{"marker":m,"effective":e,"maxSteps":null}}) })).collect(),
        _ => Vec::new(),
    }
}
/// Random argument strategy for the function.
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<serde_json::Value>> {
    use proptest::prelude::*;
    let optional = || proptest::option::of(0u32..1_000_000);
    match function {
        "validInput" => Some(optional().prop_map(|input| serde_json::json!({"input":input.map(|v| v.to_string())})).boxed()),
        "canonical" => Some((optional(), 0u32..1_000_000, optional()).prop_map(|(input, trusted, max_steps)| serde_json::json!({"marker":{"input":input.map(|v| v.to_string()),"trusted":trusted.to_string()},"maxSteps":max_steps.map(|v| v.to_string())})).boxed()),
        "recover" => Some((optional(), 0u32..1_000_000, any::<bool>()).prop_map(|(input, trusted, consistent)| {
            let effective = input.unwrap_or(trusted).to_string();
            let marker = serde_json::json!({"input":input.map(|v| v.to_string()),"trusted":trusted.to_string()});
            if consistent {
                serde_json::json!({"trusted":trusted.to_string(),"maxSteps":null,"witnessEffective":effective,"marker":marker,"witness":marker,"stored":{"marker":marker,"effective":effective,"maxSteps":null}})
            } else {
                serde_json::json!({"trusted":trusted.to_string(),"maxSteps":null,"witnessEffective":effective,"marker":null,"witness":null,"stored":null})
            }
        }).boxed()),
        "totalStepLimit" => Some((proptest::option::of(1u32..1_000_000), 1u32..1_000_000, 0u32..1_000_000).prop_map(|(explicit, nodes, allowance)| serde_json::json!({"explicit":explicit.map(|v| v.to_string()), "nodeCount":nodes.to_string(), "recoveredLoopAllowance":allowance.to_string()})).boxed()),
        _ => None,
    }
}
/// Number of distinct arguments in a complete finite domain.
pub fn exhaustive_domain_size(_function: &str) -> Option<usize> {
    None
}

/// The complete domain when an exhaustive floor is declared.
pub fn exhaustive_domain(function: &str) -> Option<Vec<serde_json::Value>> {
    let _ = function;
    None
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Services.ExecutionAdmission",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
