//! Exhaustive preflight gates for the injectable author collector.
use proptest::prelude::*;
use serde_json::{Value, json};

fn coverage_case(index: usize) -> Value {
    let (start, stop) = [
        ("1792540800", "1792627200"),
        ("1792627200", "1792670400"),
        ("1792670400", "1792717200"),
    ][index];
    json!({"request":{"start":"1792627200", "stop":"1792717200"},
        "covered":{"start":start, "stop":stop}, "utcDayStart":"1792713600"})
}

pub fn boundaries(function: &str) -> Vec<Value> {
    exhaustive_domain(function).unwrap_or_default()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "reusableCoverage" {
        return Some((0usize..3).prop_map(coverage_case).boxed());
    }
    if function == "savedSince" {
        return Some((any::<bool>(), any::<bool>()).prop_map(|(finished, failed)|
            json!({"previous":"50", "highWater":"101", "finished":finished, "failed":failed})).boxed());
    }
    (function == "canSearch").then(|| {
        (0u8..8)
            .prop_map(|bits| {
                json!({"gate": {
                    "ownerVerified": bits & 1 != 0, "cursorPreflight": bits & 2 != 0,
                    "budgetAvailable": true, "deadlineAvailable": bits & 4 != 0
                }})
            })
            .boxed()
    })
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "canSearch" => Some(8),
        "savedSince" => Some(6),
        "reusableCoverage" => Some(5),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    if function == "reusableCoverage" {
        let mut cases: Vec<_> = (0..3).map(coverage_case).collect();
        for day in ["13", "10"] {
            cases.push(json!({"request":{"start":"10", "stop":"20"},
                "covered":{"start":"5", "stop":"15"}, "utcDayStart":day}));
        }
        return Some(cases);
    }
    if function == "savedSince" {
        let mut cases: Vec<_> = [false, true]
            .into_iter()
            .flat_map(|finished| {
                [false, true].into_iter().map(move |failed| {
                    json!({
                        "previous":"50", "highWater":"101", "finished":finished, "failed":failed
                    })
                })
            })
            .collect();
        for failed in [false, true] {
            cases.push(
                json!({"previous":"old", "highWater":"new", "finished":true, "failed":failed}),
            );
        }
        return Some(cases);
    }
    (function == "canSearch").then(|| {
        (0..8)
            .map(|bits| {
                json!({"gate": {
                    "ownerVerified": bits & 1 != 0, "cursorPreflight": bits & 2 != 0,
                    "budgetAvailable": true, "deadlineAvailable": bits & 4 != 0
                }})
            })
            .collect()
    })
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.SocialWebApple.XAuthorCollection",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
