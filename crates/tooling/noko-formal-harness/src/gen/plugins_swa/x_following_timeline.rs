//! Generator definitions for Plugins.SocialWebApple.XFollowingTimeline.
use proptest::prelude::*;
use serde_json::json;

/// Boundary arguments for the function.
pub fn boundaries(function: &str) -> Vec<serde_json::Value> {
    if function == "plannedRequests" {
        [0, 1, 2, 100, 101]
            .into_iter()
            .map(|n| json!({"account":"7", "users":["a","b"], "maxUsers":n.to_string()}))
            .collect()
    } else {
        Vec::new()
    }
}
/// Random argument strategy for the function.
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<serde_json::Value>> {
    match function {
        "finalPage" => Some((any::<u32>(), 0usize..6, any::<bool>(), 1u8..6).prop_map(|(seed, count, completed, maximum)| json!({"rows":(0..count).map(|i|format!("row{seed}_{i}")).collect::<Vec<_>>(), "completed":completed, "maxResults":maximum.to_string()})).boxed()),
        "resolveAuthor" => Some((any::<u32>(), any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>()).prop_map(|(seed, has_primary, primary_matches, has_cached, cache_matches)| {let author = format!("author{seed}"); let primary = has_primary.then(|| if primary_matches {author.clone()} else {format!("other{seed}")}); let cached = has_cached.then(|| if cache_matches {author.clone()} else {format!("other{seed}")}); json!({"authorId":author,"primary":primary,"cached":cached})}).boxed()),
        "authorDelta" => Some((any::<u32>(), 0u8..32, 0u8..32, any::<bool>()).prop_map(|(seed, retained, primary, completed)| {let items = |bits: u8| (0..5).filter(|i| bits & (1 << i) != 0).map(|i|format!("author{seed}_{i}")).collect::<Vec<_>>(); json!({"retainedAuthors":items(retained),"primaryAuthors":items(primary),"completed":completed})}).boxed()),
        "plannedRequests" => Some((any::<u32>(), 0usize..5, 1u8..5).prop_map(|(seed, count, max)| json!({"account":format!("account{seed}"), "users":(0..count).map(|i| format!("user{seed}_{i}")).collect::<Vec<_>>(), "maxUsers":max.to_string()})).boxed()),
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
    module: "Plugins.SocialWebApple.XFollowingTimeline",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
