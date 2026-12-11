//! Inputs for credential source and expiry decisions.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "select" => (0..16).map(|n| json!({"explicit":n & 1 != 0,"stored":n & 2 != 0,"legacy":n & 4 != 0,"revoked":n & 8 != 0})).collect(),
        "refreshDue" => [0, 1, u64::MAX - 1, u64::MAX].into_iter().flat_map(|now| [0, 1, u64::MAX].into_iter().flat_map(move |expires_at| [0, 1, u64::MAX].into_iter().map(move |margin| json!({"now":now.to_string(),"expiresAt":expires_at.to_string(),"margin":margin.to_string()})))).collect(),
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "select" => Some((any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>()).prop_map(|(explicit, stored, legacy, revoked)| json!({"explicit":explicit,"stored":stored,"legacy":legacy,"revoked":revoked})).boxed()),
        "refreshDue" => Some((any::<u64>(), any::<u64>(), any::<u64>()).prop_map(|(now, expires_at, margin)| json!({"now":now.to_string(),"expiresAt":expires_at.to_string(),"margin":margin.to_string()})).boxed()),
        _ => None,
    }
}

/// Number of distinct arguments in the complete finite domain.
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "select" => Some(16),
        _ => None,
    }
}

/// The complete domain when an exhaustive floor is declared.
pub fn exhaustive_domain(function: &str) -> Option<Vec<serde_json::Value>> {
    match function {
        "select" => Some(boundaries(function)),
        _ => None,
    }
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Common.GoogleTokenSource",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
