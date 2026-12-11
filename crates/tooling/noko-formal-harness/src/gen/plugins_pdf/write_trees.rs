//! Boundary inputs for outline promotion and tree-limit recomputation.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn leaf(name: bool, pairs: &[(u8, u8)]) -> Value {
    let pairs: Vec<Value> = pairs
        .iter()
        .map(|(key, value)| {
            if name {
                json!([[key.to_string()], value.to_string()])
            } else {
                json!([key.to_string(), value.to_string()])
            }
        })
        .collect();
    json!({"kind":"leaf", "pairs":pairs})
}
fn trees(name: bool) -> Vec<Value> {
    vec![
        leaf(name, &[]),
        leaf(name, &[(0, 1)]),
        leaf(name, &[(1, 1), (127, 2), (255, 3)]),
        json!({"kind":"branch","children":[leaf(name, &[(1, 1)]), leaf(name, &[(2, 2), (255, 3)])]}),
        json!({"kind":"branch","children":[
            json!({"kind":"branch","children":[leaf(name, &[(0, 1), (128, 2)])]}),
            leaf(name, &[(255, 3)])
        ]}),
    ]
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "promoteOutline" => {
            let child = json!({"id":"2","dest":"2","closed":false,"children":[]});
            let grandchild = json!({"id":"3","dest":"3","closed":true,"children":[]});
            let tree = json!({"id":"1","dest":"1","closed":true,"children":[child, grandchild]});
            vec![
                json!({"tree":tree,"removed":[]}),
                json!({"tree":tree,"removed":["1"]}),
                json!({"tree":tree,"removed":["2"]}),
                json!({"tree":tree,"removed":["1","2","3"]}),
            ]
        }
        "relink" => {
            let child = json!({"id":"2","dest":null,"closed":false,"children":[]});
            let sibling = json!({"id":"3","dest":null,"closed":true,"children":[]});
            let tree = json!({"id":"1","dest":"1","closed":false,"children":[child, sibling]});
            vec![
                json!({"parent":null,"trees":[]}),
                json!({"parent":null,"trees":[tree]}),
                json!({"parent":"9","trees":[child, sibling]}),
            ]
        }
        "pruneNameTree" | "pruneNumberTree" => trees(function == "pruneNameTree")
            .into_iter()
            .flat_map(|tree| {
                [
                    json!({"tree":tree,"removed":[]}),
                    json!({"tree":tree,"removed":["1"]}),
                    json!({"tree":tree,"removed":["1","2","3"]}),
                ]
            })
            .collect(),
        "recomputeNameLimits" | "recomputeNumberLimits" => trees(function == "recomputeNameLimits")
            .into_iter()
            .map(|tree| json!({"tree":tree}))
            .collect(),
        _ => vec![],
    }
}
/// Generate sorted byte/numeric keys and varied removals, preserving key order
/// across branches so the input represents a valid PDF tree.
fn random_tree(name: bool) -> BoxedStrategy<Value> {
    (
        proptest::collection::btree_map(0u8..=255, 0u8..=15, 0..20),
        0u8..3,
    )
        .prop_map(move |(pairs, shape)| {
            let pairs: Vec<_> = pairs
                .into_iter()
                .enumerate()
                .map(|(index, (key, value))| (key, if name { value } else { index as u8 }))
                .collect();
            if shape != 0 && pairs.len() > 1 {
                let midpoint = pairs.len() / 2;
                let first = leaf(name, &pairs[..midpoint]);
                let first = if shape == 2 {
                    json!({"kind":"branch", "children":[first]})
                } else {
                    first
                };
                json!({"kind":"branch", "children":[
                    first, leaf(name, &pairs[midpoint..])
                ]})
            } else {
                leaf(name, &pairs)
            }
        })
        .boxed()
}

pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "promoteOutline" | "relink" => {
            let relink = function == "relink";
            Some((1u8..=32, any::<u8>(), proptest::collection::btree_set(1u8..=5, 0..=5))
                .prop_map(move |(base, flags, removed)| {
                    // Unique IDs and at most five nodes keep the real-PDF
                    // fixture within its bounds while varying tree shape,
                    // destinations, and open/closed states independently.
                    let leaf = |id: u8, bit: u8| json!({
                        "id":(base + id).to_string(),
                        "dest":if flags & bit == 0 { Some(id.to_string()) } else { None },
                        "closed":flags & (bit << 1) != 0,
                        "children":[]
                    });
                    let child = json!({"id":(base + 2).to_string(),"dest":"2",
                        "closed":flags & 2 != 0,
                        "children":if flags & 4 == 0 {vec![leaf(4, 16),leaf(5, 64)]} else {vec![leaf(4, 16)]}});
                    let tree = json!({"id":(base + 1).to_string(),
                        "dest":if flags & 8 == 0 { Some("1") } else { None },
                        "closed":flags & 1 != 0,
                        "children":if flags & 32 == 0 {vec![child,leaf(3, 16)]} else {vec![child]}});
                    if relink {
                        json!({"parent":null,"trees":[tree]})
                    } else {
                        json!({"tree":tree,"removed":removed.into_iter().map(|v| v.to_string()).collect::<Vec<_>>()})
                    }
                }).boxed())
        }
        "pruneNameTree" | "pruneNumberTree" => {
            let name = function == "pruneNameTree";
            Some((random_tree(name), proptest::collection::btree_set(0u8..=15, 0..8))
                .prop_map(|(tree, removed)| json!({"tree":tree,"removed":removed.into_iter().map(|v| v.to_string()).collect::<Vec<_>>()}))
                .boxed())
        }
        "recomputeNameLimits" | "recomputeNumberLimits" => {
            let name = function == "recomputeNameLimits";
            Some(
                random_tree(name)
                    .prop_map(|tree| json!({"tree":tree}))
                    .boxed(),
            )
        }
        _ => {
            let values = boundaries(function);
            if values.is_empty() {
                None
            } else {
                Some(proptest::sample::select(values).boxed())
            }
        }
    }
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Pdf.WriteTrees",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
