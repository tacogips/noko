//! Generator definitions for Core.CacheBoundIO.
use proptest::prelude::*;

/// Boundary arguments for the function.
pub fn boundaries(function: &str) -> Vec<serde_json::Value> {
    if function == "publishSeed" {
        vec![
            serde_json::json!({"state":{"stage":{"kind":"committed","fields":{}},"destination":{"kind":"absent","fields":{}}}}),
            serde_json::json!({"state":{"stage":{"kind":"committed","fields":{}},"destination":{"kind":"foreign","fields":{}}}}),
        ]
    } else {
        Vec::new()
    }
}
/// Random argument strategy for the function.
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<serde_json::Value>> {
    (function == "publishSeed").then(|| proptest::sample::select(boundaries(function)).boxed())
}
/// Number of distinct arguments in a complete finite domain.
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "publishSeed").then_some(2)
}

/// The complete domain when an exhaustive floor is declared.
pub fn exhaustive_domain(function: &str) -> Option<Vec<serde_json::Value>> {
    (function == "publishSeed").then(|| boundaries(function))
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.CacheBoundIO",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
