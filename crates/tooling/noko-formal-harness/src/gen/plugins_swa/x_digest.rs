//! Unique, nonempty source IDs avoid Rust's duplicate-ID rejection and deduplication.
use proptest::prelude::*;
use serde_json::{Value, json};

fn arguments(function: &str, selected: u8, proposed: u8) -> Value {
    let ids = |mask: u8| {
        (0..8)
            .filter(|i| mask & (1 << i) != 0)
            .map(|i| format!("{}", i + 1))
            .collect::<Vec<_>>()
    };
    let selected = ids(selected);
    let proposed = ids(proposed);
    if function == "retainedSources" {
        json!({"selected":selected,"proposed":proposed})
    } else {
        let split = proposed.len() / 2;
        json!({"selected":selected,"topics":[&proposed[..split], &proposed[split..]]})
    }
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "retainedSources" | "retainedTopics" => vec![
            arguments(function, 0, 0),
            arguments(function, 255, 255),
            arguments(function, 0, 255),
        ],
        "shouldSend" => vec![
            json!({"topics": [], "nonblankReply": true}),
            json!({"topics": [["1"]], "nonblankReply": true}),
        ],
        "settledCursor" => vec![
            json!({"previous":"", "candidate":"", "published":true}),
            json!({"previous":"123", "candidate":"456", "published":true}),
            json!({"previous":"123", "candidate":"456", "published":false}),
        ],
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "retainedSources" => Some(
            (any::<u8>(), any::<u8>())
                .prop_map(|(a, b)| arguments("retainedSources", a, b))
                .boxed(),
        ),
        "retainedTopics" => Some(
            (any::<u8>(), any::<u8>())
                .prop_map(|(a, b)| arguments("retainedTopics", a, b))
                .boxed(),
        ),
        "shouldSend" => Some(
            (proptest::collection::btree_set(1u8..=32, 0..13), 1usize..=4)
                .prop_map(|(ids, chunk_size)| {
                    let ids: Vec<String> = ids.into_iter().map(|id| id.to_string()).collect();
                    let topics: Vec<Vec<String>> =
                        ids.chunks(chunk_size).map(<[String]>::to_vec).collect();
                    json!({"topics": topics, "nonblankReply": true})
                })
                .boxed(),
        ),
        "settledCursor" => Some(
            (
                any::<u64>(),
                proptest::option::of(any::<u64>()),
                any::<bool>(),
            )
                .prop_map(|(previous, candidate, published)| {
                    json!({
                        "previous": previous.to_string(),
                        "candidate": candidate.map(|id| id.to_string()).unwrap_or_default(),
                        "published": published,
                    })
                })
                .boxed(),
        ),
        _ => None,
    }
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.SocialWebApple.XDigest",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
