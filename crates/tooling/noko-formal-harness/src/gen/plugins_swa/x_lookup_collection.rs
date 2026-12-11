//! Shared-domain lookup availability inputs with unique requested IDs.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn dispatch_case(index: usize) -> Value {
    let admitted = index & 1 != 0;
    let ready = index & 2 != 0;
    let owner = ["verified", "mismatch", "unavailable"][(index / 4) % 3];
    let count = index / 12;
    let ids: Vec<String> = (0..count).map(|i| (101 + i).to_string()).collect();
    json!({"admitted":admitted, "requested":ids, "owner":{"kind":owner,"fields":{}}, "canLookup":ready})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "returnedIds" | "pendingIds" => vec![
            json!({"ids":[],"limit":"0","accepted":[]}),
            json!({"ids":["1","2"],"limit":"1","accepted":["1","2"]}),
        ],
        "dispatches" => exhaustive_domain(function).unwrap_or_default(),
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "dispatches" => Some((0usize..36).prop_map(dispatch_case).boxed()),
        "returnedIds" | "pendingIds" => Some(
            (
                proptest::collection::btree_set(1_u32..1000, 0..12),
                any::<u16>(),
                0_u8..15,
            )
                .prop_map(|(ids, mask, limit)| {
                    let ids = ids.into_iter().map(|id| id.to_string()).collect::<Vec<_>>();
                    let accepted = ids
                        .iter()
                        .enumerate()
                        .filter(|(i, _)| mask & (1 << i) != 0)
                        .map(|(_, id)| id.clone())
                        .collect::<Vec<_>>();
                    json!({"ids":ids,"limit":limit.to_string(),"accepted":accepted})
                })
                .boxed(),
        ),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "dispatches").then_some(39)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "dispatches").then(|| {
        let mut cases: Vec<_> = (0..36).map(dispatch_case).collect();
        cases.push(json!({"admitted":true, "requested":["a"],
            "owner":{"kind":"verified", "fields":{}}, "canLookup":true}));
        cases.extend([100, 101].into_iter().map(|count| {
            let ids: Vec<String> = (0..count).map(|i| (101 + i).to_string()).collect();
            json!({"admitted":false, "requested":ids, "owner":{"kind":"verified","fields":{}}, "canLookup":true})
        }));
        cases
    })
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.SocialWebApple.XLookupCollection",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
