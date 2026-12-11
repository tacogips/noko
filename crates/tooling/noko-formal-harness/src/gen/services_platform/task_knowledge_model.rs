//! Inputs for task graph insertion.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn note_input(chat: bool, read_only: bool, human: bool, actor_human: bool, stale: bool) -> Value {
    let variant = |kind| json!({"kind":kind,"fields":{}});
    json!({"existing":{"noteId":"1","ownerTopicId":"1", "category":if chat { variant("chatLog") } else { json!({"kind":"knowledge","fields":{"catId":"1"}}) }, "provenance":variant(if human {"human"} else {"ai"}), "readOnly":read_only || chat,"revision":"1"},"actor":variant(if actor_human {"human"} else {"ai"}),"expectedRev":if stale {"2"} else {"1"},"kind":variant("updateBody")})
}
fn edge(p: u64, c: u64) -> Value {
    json!({"parent":p.to_string(),"child":c.to_string()})
}
fn input(n: u16, case: u8) -> Value {
    let n = u64::from(n) * 32;
    let (edges, parent, child) = match case % 4 {
        0 => (vec![], n, n),
        1 => (vec![edge(n, n + 1), edge(n + 1, n + 2)], n + 2, n),
        2 => (vec![edge(n, n + 1)], n, n + 1),
        _ => (vec![edge(n, n + 1)], n + 1, n + 2),
    };
    json!({"edges":edges,"parent":parent.to_string(),"child":child.to_string()})
}
fn random_graph(mask: u32, candidate: u8) -> Value {
    let mut pairs = Vec::new();
    let mut bit = 0;
    for parent in 0..8_u64 {
        for child in parent + 1..8_u64 {
            if mask & (1 << bit) != 0 && pairs.len() < 20 {
                pairs.push((parent, child));
            }
            bit += 1;
        }
    }
    let (parent, child) = match (candidate % 4, pairs.first()) {
        (0, Some(&(p, c))) => (p, c),
        (1, Some(&(p, c))) => (c, p),
        (2, _) => (u64::from(candidate % 8), u64::from(candidate % 8)),
        _ => (u64::from(candidate % 8), u64::from((candidate / 8) % 8)),
    };
    let edges: Vec<_> = pairs.into_iter().map(|(p, c)| edge(p, c)).collect();
    json!({"edges":edges,"parent":parent.to_string(),"child":child.to_string()})
}
fn count_input(n: u16, count: u8) -> Value {
    let base = u64::from(n) * 32;
    let edges: Vec<_> = (0..u64::from(count % 5))
        .map(|i| edge(base + i + 1, base))
        .collect();
    json!({"edges":edges,"item":base.to_string()})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "allowNoteMutation" => vec![note_input(false, false, false, false, false)],
        "addWorkEdge" => {
            let mut values: Vec<_> = (0..4).map(|c| input(0, c)).collect();
            let edges: Vec<_> = (1..=20).map(|p| edge(p, 0)).collect();
            values.push(json!({"edges":edges,"parent":"21","child":"0"}));
            values
        }
        "parentCount" => (0..5).map(|c| count_input(0, c)).collect(),
        "filterValidatedJev" => vec![
            json!({"authorizedIds":["1"],"minScoreMilli":"500","jevOut":[{"docId":"1","scoreMilli":"500"},{"docId":"1","scoreMilli":"1000"},{"docId":"1","scoreMilli":"1001"},{"docId":"2","scoreMilli":"750"}]}),
            json!({"authorizedIds":["1"],"minScoreMilli":u64::MAX.to_string(),"jevOut":[{"docId":"1","scoreMilli":u64::MAX.to_string()}]}),
            json!({"authorizedIds":[],"minScoreMilli":"0","jevOut":[{"docId":"1","scoreMilli":"0"}]}),
        ],
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "allowNoteMutation" => Some((any::<bool>(),any::<bool>(),any::<bool>(),any::<bool>(),any::<bool>(), any::<u16>()).prop_map(|(a,b,c,d,e,id)| { let mut value = note_input(a,b,c,d,e); value["existing"]["noteId"] = json!(id.to_string()); value }).boxed()),
        "addWorkEdge" => Some(
            (any::<u32>(), any::<u8>())
                .prop_map(|(mask, candidate)| random_graph(mask, candidate))
                .boxed(),
        ),
        "filterValidatedJev" => Some(
            (proptest::collection::vec(0u64..8, 0..8), 0u64..1200, proptest::collection::vec((0u64..8, 0u64..1200), 0..12))
                .prop_map(|(ids, min, items)| json!({"authorizedIds":ids.into_iter().map(|v| v.to_string()).collect::<Vec<_>>(), "minScoreMilli":min.to_string(), "jevOut":items.into_iter().map(|(id, score)| json!({"docId":id.to_string(),"scoreMilli":score.to_string()})).collect::<Vec<_>>()})).boxed(),
        ),
        "parentCount" => Some(
            (any::<u16>(), 0u8..5)
                .prop_map(|(n, c)| count_input(n, c))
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
    module: "Services.TaskKnowledgeModel",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
