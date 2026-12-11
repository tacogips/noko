//! Routing cases include absent and tied priorities and all decision types.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn variant(kind: &str) -> Value {
    json!({"kind":kind,"fields":{}})
}
fn monitor_domain() -> Vec<Value> {
    [false, true]
        .into_iter()
        .flat_map(|cancel| {
            [false, true]
                .into_iter()
                .map(move |matches| json!({"isCancelRequested":cancel,"tokenMatches":matches}))
        })
        .collect()
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "launchRank" => [
            "preflighted",
            "launchAuthorized",
            "monitorBound",
            "nodeStarted",
        ]
        .into_iter()
        .map(|kind| json!({"_a":variant(kind)}))
        .collect(),
        "decideMonitorPoll" => monitor_domain(),
        "settle" => vec![
            json!({"route":variant("work"),"ds":[],"eligible":[],"priority":[]}),
            json!({"route":variant("work"),"ds":[{"specialistId":"z","kind":variant("claim")},{"specialistId":"a","kind":variant("claim")}],"eligible":["z","a"],"priority":[]}),
            json!({"route":variant("work"),"ds":[{"specialistId":"z","kind":variant("status")},{"specialistId":"a","kind":variant("claim")}],"eligible":["z","a"],"priority":["z"]}),
        ],
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "launchRank" {
        return Some(proptest::sample::select(boundaries(function)).boxed());
    }
    if function == "decideMonitorPoll" {
        return Some(proptest::sample::select(monitor_domain()).boxed());
    }
    if function != "settle" {
        return None;
    }
    Some((0usize..3, proptest::collection::vec((0usize..6, 0usize..4), 0..10), proptest::collection::vec(0usize..6, 0..8), proptest::collection::vec(0usize..6, 0..8)).prop_map(|(r, ds, eligible, priority)| {
        let names = ["a", "b", "c", "d", "x", "z"];
        let decisions = ["status", "claim", "clarify", "decline"];
        json!({"route":variant(["work","status","cancel"][r]),"ds":ds.into_iter().map(|(id,k)| json!({"specialistId":names[id],"kind":variant(decisions[k])})).collect::<Vec<_>>(),"eligible":eligible.into_iter().map(|id| names[id]).collect::<Vec<_>>(),"priority":priority.into_iter().map(|id| names[id]).collect::<Vec<_>>()})
    }).boxed())
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|v| v.len())
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    if function == "launchRank" {
        return Some(boundaries(function));
    }
    (function == "decideMonitorPoll").then(monitor_domain)
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.SpecialistStore",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
