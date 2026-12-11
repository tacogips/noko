//! Generator definitions for Services.HttpAdmission.

/// Boundary arguments for the function.
pub fn boundaries(function: &str) -> Vec<serde_json::Value> {
    if matches!(function, "routeRequest" | "dispatch") {
        return [
            vec![],
            vec!["healthz"],
            vec!["overview"],
            vec!["graphql"],
            vec!["api", "v1", "auth", "status"],
            vec!["api", "v1", "pairing", "redeem"],
            vec!["distributed", "v1", "worker"],
            vec!["asset"],
        ]
        .into_iter()
        .flat_map(|path| {
            ["get", "head", "post", "other"].into_iter().map(
                move |method| serde_json::json!({"method":{"kind":method,"fields":{}},"path":path}),
            )
        })
        .collect();
    }
    exhaustive_domain(function).unwrap_or_default()
}
/// Random argument strategy for the function.
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<serde_json::Value>> {
    use proptest::prelude::*;
    if let Some(domain) = exhaustive_domain(function) {
        return Some(proptest::sample::select(domain).boxed());
    }
    if !matches!(function, "routeRequest" | "dispatch") {
        return None;
    }
    Some((0u8..4, 0u8..5, 0u32..1_000_000).prop_map(|(method, prefix, n)| {
        let suffix = format!("item{n}");
        let path = match prefix { 0 => vec![suffix], 1 => vec!["api".into(), "v1".into(), suffix], 2 => vec!["api".into(), "v1".into(), "auth".into(), suffix], 3 => vec!["graphql".into()], _ => vec!["healthz".into()] };
        serde_json::json!({"method":{"kind":(["get", "head", "post", "other"][usize::from(method)]),"fields":{}},"path":path})
    }).boxed())
}
/// Number of distinct arguments in a complete finite domain.
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|v| v.len())
}

/// The complete domain when an exhaustive floor is declared.
pub fn exhaustive_domain(function: &str) -> Option<Vec<serde_json::Value>> {
    if !matches!(function, "bodyLimit" | "noStore") {
        return None;
    }
    let mut values = vec![serde_json::json!({"a":{"kind":"staticAsset","fields":{}}})];
    for kind in ["auth", "health", "overview", "graphql", "api"] {
        values.push(
            serde_json::json!({"a":{"kind":"routed","fields":{"route":{"kind":kind,"fields":{}}}}}),
        );
    }
    Some(values)
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Services.HttpAdmission",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
