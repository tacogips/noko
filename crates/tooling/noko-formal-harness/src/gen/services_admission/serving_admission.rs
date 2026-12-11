//! Replayable controller states for serving operations.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn input(next: u8, present: bool, lease: bool, id: u16) -> Value {
    let current = present.then(|| json!({"id":id.to_string(),"lease":if lease {json!({"requestId":format!("r{id}"),"deadline":id.to_string()})} else {Value::Null}}));
    json!({"controller":{"next":next.to_string(),"current":current}})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "shutdownDelayMs" {
        return [(0u64,0u64),(249,99),(250,100),(251,101)].into_iter().map(|(a,b)| json!({"cooperativeElapsed":a.to_string(),"abortJoinElapsed":b.to_string()})).collect();
    }
    if matches!(function, "publish" | "stop") {
        vec![
            input(0, false, false, 0),
            input(1, true, true, 0),
            input(32, true, false, 32),
        ]
    } else {
        vec![]
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "shutdownDelayMs" {
        return Some((any::<u64>(),any::<u64>()).prop_map(|(a,b)| json!({"cooperativeElapsed":a.to_string(),"abortJoinElapsed":b.to_string()})).boxed());
    }
    matches!(function, "publish" | "stop").then(|| {
        (0u8..33, any::<bool>(), any::<bool>(), any::<u16>())
            .prop_map(|(n, p, l, id)| input(n, p, l, id))
            .boxed()
    })
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Services.ServingAdmission",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
