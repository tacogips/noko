//! Inputs for privilege tables and authorized schema projection.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn tag(kind: &str) -> Value {
    json!({"kind":kind,"fields":{}})
}
fn config(mask: u16) -> Value {
    let all: Vec<Value> = (0..9)
        .map(|i| {
            json!([
                tag(["query", "mutation", "command"][i / 3]),
                format!("field{i}")
            ])
        })
        .collect();
    let authorized: Vec<Value> = all
        .iter()
        .enumerate()
        .filter(|(i, _)| mask & (1 << i) != 0)
        .map(|(_, v)| v.clone())
        .collect();
    let full = json!({"operations":all,"isReadOnly":false});
    json!({"cfg":{"fullCatalog":full,"authorizedCatalog":{"operations":authorized,"isReadOnly":false},"resolvers":[]}})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "tierForbidden" => ["reader", "writer", "admin"]
            .iter()
            .map(|tier| json!({"x":tag(tier)}))
            .collect(),
        "printedSchema" => [0, 1, 7, 56, 448, 511].into_iter().map(config).collect(),
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "tierForbidden" => Some(prop::sample::select(boundaries(function)).boxed()),
        "printedSchema" => Some((0u16..512).prop_map(config).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "tierForbidden" => Some(3),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    match function {
        "tierForbidden" => Some(boundaries(function)),
        _ => None,
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Protocol.GatewayKitTier",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
