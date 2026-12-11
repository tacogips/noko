//! Generator definitions for Services.ApiKeyAdmission.

/// Boundary arguments for the function.
pub fn boundaries(function: &str) -> Vec<serde_json::Value> {
    domain_examples(function).unwrap_or_default()
}
/// Random argument strategy for the function.
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<serde_json::Value>> {
    use proptest::prelude::*;
    if function == "admitKey" {
        return Some((proptest::option::of(0u32..1_000_000), 0u32..1_000_000, any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>(), 0u8..3).prop_map(|(expiry, now, digest, revoked, key_worker, request_worker, binding)| {
            let variant = |kind| serde_json::json!({"kind":kind,"fields":{}});
            serde_json::json!({"key":{"purpose":variant(if key_worker {"worker"} else {"client"}),"workerId":if key_worker {Some("worker-a")} else {None},"activation":null,"explicitlyRevoked":revoked,"expiresAt":expiry.map(|n| n.to_string()),"persistedScope":null},"request":{"purpose":variant(if request_worker {"worker"} else {"client"}),"workerId":match binding {0 => None, 1 => Some("worker-a"), _ => Some("worker-b")},"now":now.to_string(),"digestMatches":digest}})
        }).boxed());
    }
    let examples = domain_examples(function)?;
    Some(
        (0usize..examples.len(), 0u64..1_000_000)
            .prop_map(move |(index, n)| {
                let mut value = examples[index].clone();
                value["key"]["expiresAt"] = serde_json::json!(n.to_string());
                value
            })
            .boxed(),
    )
}
/// Number of distinct arguments in a complete finite domain.
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    let _ = function;
    None
}

/// The complete domain when an exhaustive floor is declared.
pub fn exhaustive_domain(_function: &str) -> Option<Vec<serde_json::Value>> {
    None
}

fn domain_examples(function: &str) -> Option<Vec<serde_json::Value>> {
    if !matches!(
        function,
        "KeyRecord.effectiveActivation" | "KeyRecord.scope"
    ) {
        return None;
    }
    let variant = |kind: &str| serde_json::json!({"kind":kind,"fields":{}});
    let mut values = Vec::new();
    for activation in [None, Some("active"), Some("provisional"), Some("revoked")] {
        for revoked in [false, true] {
            for scope in [None, Some("read"), Some("operate"), Some("admin")] {
                values.push(serde_json::json!({"key":{"purpose":variant("client"),"workerId":null,"activation":activation.map(variant),"explicitlyRevoked":revoked,"expiresAt":null,"persistedScope":scope.map(variant)}}));
            }
        }
    }
    Some(values)
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Services.ApiKeyAdmission",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
