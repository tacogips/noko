//! Small page selections used by the write-tier relation.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn selection(values: &[u8]) -> Value {
    json!({"kept": values.iter().map(ToString::to_string).collect::<Vec<_>>()})
}
fn graph() -> Value {
    json!({
        "nodes": [["1","catalog"],["2","pagesNode"],["3","page"],["4","page"],
                  ["5","fileSpec"],["6","field"],["7","annotWidget"],["8","annotWidget"]],
        "edges": [["1","kids","2"],["2","kids","3"],["2","kids","4"],
                  ["3","parent","2"],["4","parent","2"],["3","af","5"],
                  ["4","af","5"],["6","kids","7"],["6","kids","8"],
                  ["7","p","3"],["8","p","4"]],
        "root":"1"
    })
}
fn page_graph(count: u8) -> Value {
    let mut nodes = vec![json!(["1", "catalog"]), json!(["2", "pagesNode"])];
    let mut edges = vec![json!(["1", "kids", "2"])];
    for id in 3..3 + count {
        let id = id.to_string();
        nodes.push(json!([id, "page"]));
        edges.push(json!(["2", "kids", id]));
        edges.push(json!([id, "parent", "2"]));
    }
    json!({"nodes": nodes, "edges": edges, "root": "1"})
}
fn varied_graph(count: u8, mask: u16) -> Value {
    let mut nodes = vec![
        json!(["1", "catalog"]),
        json!(["2", "pagesNode"]),
        json!(["30", "fileSpec"]),
        json!(["31", "field"]),
        json!(["32", "structRoot"]),
        json!(["33", "structElem"]),
    ];
    let mut edges = vec![
        json!(["1", "kids", "2"]),
        json!(["1", "other", "32"]),
        json!(["32", "k", "33"]),
    ];
    for page in 0..count {
        let id = (page + 3).to_string();
        let widget = (page + 40).to_string();
        nodes.push(json!([id, "page"]));
        nodes.push(json!([widget, "annotWidget"]));
        edges.push(json!(["2", "kids", id]));
        edges.push(json!([id, "parent", "2"]));
        edges.push(json!(["31", "kids", widget]));
        edges.push(json!([widget, "p", id]));
        if mask & (1 << page) != 0 {
            edges.push(json!([id, "af", "30"]));
        }
    }
    edges.push(json!(["33", "pg", "3"]));
    json!({"nodes": nodes, "edges": edges, "root": "1"})
}

// Exercise the depth limit without exceeding the graph node cap: destination
// names live in the destination environment, not in the document graph.
fn destination_chain(length: usize) -> Value {
    let names: Vec<Value> = (0..length)
        .map(|index| {
            let next = if index + 1 == length {
                json!({"kind": "page", "value": "3"})
            } else {
                json!({"kind": "name", "value": format!("n{}", index + 1)})
            };
            json!([format!("n{index}"), next])
        })
        .collect();
    json!({"env": {"names": names, "objects": []}, "removed": [],
        "fuel": "129", "dest": {"kind": "name", "value": "n0"}})
}

// The structure element is reachable only through ParentTree and outline SE,
// rather than through the structure root's K entries.
fn parent_tree_only_graph(fallback: bool) -> Value {
    let mut edges = vec![
        json!(["1", "kids", "2"]),
        json!(["2", "kids", "3"]),
        json!(["2", "kids", "4"]),
        json!(["3", "parent", "2"]),
        json!(["4", "parent", "2"]),
        json!(["1", "other", "5"]),
        json!(["5", "parentTree", "6"]),
        json!(["5", "k", "11"]),
        json!(["11", "pg", "4"]),
        json!(["6", "other", "7"]),
        json!(["7", "pg", "3"]),
        json!(["1", "other", "8"]),
        json!(["8", "first", "9"]),
        json!(["8", "last", "9"]),
        json!(["9", "parent", "8"]),
        json!(["9", "se", "7"]),
    ];
    if fallback {
        edges.push(json!(["5", "idTree", "10"]));
    }
    json!({"nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"],
        ["4", "page"], ["5", "structRoot"], ["6", "numberNode"],
        ["7", "structElem"], ["8", "outlineRoot"], ["9", "outlineItem"],
        ["10", "nameNode"], ["11", "structElem"]], "edges": edges, "root": "1"})
}

pub(crate) fn malformed_k_fallback_fixture() -> Value {
    let mut doc = parent_tree_only_graph(false);
    doc["nodes"]
        .as_array_mut()
        .unwrap()
        .push(json!(["12", "other"]));
    doc["edges"]
        .as_array_mut()
        .unwrap()
        .push(json!(["5", "malformedK", "12"]));
    json!({"doc": doc, "indices": ["1"]})
}

fn shared_file_graph() -> Value {
    json!({"nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"],
        ["4", "page"], ["5", "fileSpec"]], "edges": [
        ["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"],
        ["3", "parent", "2"], ["4", "parent", "2"],
        ["3", "af", "5"], ["4", "af", "5"]], "root": "1"})
}

fn link_destination_graph(target: &str) -> Value {
    json!({"nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"],
        ["4", "page"], ["5", "annotLink"]], "edges": [
        ["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"],
        ["3", "parent", "2"], ["4", "parent", "2"],
        ["4", "annots", "5"], ["5", "dest", target]], "root": "1"})
}

fn link_goto_graph(target: &str) -> Value {
    let mut doc = link_destination_graph(target);
    doc["nodes"]
        .as_array_mut()
        .unwrap()
        .push(json!(["6", "gotoAction"]));
    let edges = doc["edges"].as_array_mut().unwrap();
    edges.retain(|edge| edge != &json!(["5", "dest", target]));
    edges.extend([json!(["5", "a", "6"]), json!(["6", "dest", target])]);
    doc
}

fn link_destination_dict_graph(target: &str) -> Value {
    let mut doc = link_destination_graph(target);
    doc["nodes"]
        .as_array_mut()
        .unwrap()
        .push(json!(["6", "other"]));
    let edges = doc["edges"].as_array_mut().unwrap();
    edges.retain(|edge| edge != &json!(["5", "dest", target]));
    edges.extend([json!(["5", "dest", "6"]), json!(["6", "dest", target])]);
    doc
}

fn link_named_destination_graph(target: &str) -> Value {
    let mut doc = link_destination_graph(target);
    doc["nodes"].as_array_mut().unwrap().extend([
        json!(["6", "other"]),
        json!(["7", "nameNode"]),
        json!(["8", "destinationName:chapter"]),
    ]);
    let edges = doc["edges"].as_array_mut().unwrap();
    edges.retain(|edge| edge != &json!(["5", "dest", target]));
    edges.extend([
        json!(["1", "names", "6"]),
        json!(["6", "dests", "7"]),
        json!(["7", "names", "8"]),
        json!(["8", "dest", target]),
        json!(["5", "dest", "8"]),
    ]);
    doc
}

fn mixed_field_graph() -> Value {
    json!({"nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"],
        ["4", "page"], ["5", "other"], ["6", "field"],
        ["7", "annotWidget"], ["8", "annotWidget"]], "edges": [
        ["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"],
        ["3", "parent", "2"], ["4", "parent", "2"],
        ["1", "acroForm", "5"], ["5", "fields", "6"],
        ["6", "kids", "7"], ["6", "kids", "8"],
        ["7", "parent", "6"], ["8", "parent", "6"],
        ["3", "annots", "7"], ["4", "annots", "8"],
        ["7", "p", "3"], ["8", "p", "4"]], "root": "1"})
}

fn xfa_graph() -> Value {
    json!({"nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"],
        ["4", "page"], ["5", "other"], ["6", "other"]], "edges": [
        ["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"],
        ["3", "parent", "2"], ["4", "parent", "2"],
        ["1", "acroForm", "5"], ["5", "xfa", "6"]], "root": "1"})
}

fn outline_cycle_graph(link: &str) -> Value {
    json!({"nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"],
        ["4", "page"], ["5", "outlineRoot"], ["6", "outlineItem"]], "edges": [
        ["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"],
        ["3", "parent", "2"], ["4", "parent", "2"], ["1", "other", "5"],
        ["5", "first", "6"], ["5", "last", "6"], ["6", "parent", "5"],
        ["6", link, "6"]], "root": "1"})
}

fn self_parent_field_graph() -> Value {
    json!({"nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"],
        ["4", "page"], ["5", "other"], ["6", "field"]], "edges": [
        ["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"],
        ["3", "parent", "2"], ["4", "parent", "2"], ["1", "acroForm", "5"],
        ["5", "fields", "6"], ["6", "parent", "6"]], "root": "1"})
}

fn kids_cycle_graph() -> Value {
    json!({"nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"],
        ["4", "page"], ["5", "pagesNode"]], "edges": [
        ["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"],
        ["2", "kids", "5"], ["5", "kids", "2"],
        ["3", "parent", "2"], ["4", "parent", "2"], ["5", "parent", "2"]], "root": "1"})
}

fn removed_structure_alias_graph() -> Value {
    json!({"nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"],
        ["4", "page"], ["5", "structRoot"], ["6", "structElem"],
        ["7", "outlineRoot"], ["8", "outlineItem"]], "edges": [
        ["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"],
        ["3", "parent", "2"], ["4", "parent", "2"], ["1", "other", "5"],
        ["5", "k", "6"], ["6", "pg", "3"], ["1", "other", "7"],
        ["7", "first", "8"], ["7", "last", "8"], ["8", "parent", "7"],
        ["8", "se", "6"]], "root": "1"})
}

fn nested_field_graph() -> Value {
    let mut doc = mixed_field_graph();
    doc["nodes"]
        .as_array_mut()
        .unwrap()
        .push(json!(["9", "field"]));
    let edges = doc["edges"].as_array_mut().unwrap();
    edges.retain(|edge| edge != &json!(["6", "kids", "7"]) && edge != &json!(["7", "parent", "6"]));
    edges.extend([
        json!(["6", "kids", "9"]),
        json!(["9", "parent", "6"]),
        json!(["9", "kids", "7"]),
        json!(["7", "parent", "9"]),
    ]);
    doc
}

fn inherited_structure_page_graph() -> Value {
    let mut doc = removed_structure_alias_graph();
    doc["nodes"]
        .as_array_mut()
        .unwrap()
        .push(json!(["9", "structElem"]));
    let edges = doc["edges"].as_array_mut().unwrap();
    edges.extend([json!(["6", "k", "9"]), json!(["9", "parent", "6"])]);
    doc
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "deletePages" | "extractPages" => {
            let doc = page_graph(3);
            let mut cases = [
                vec![], vec![1], vec![2], vec![3], vec![1, 2, 3],
                vec![3, 1], vec![1, 1], vec![0], vec![4],
            ]
            .iter()
            .map(|indices| json!({"doc": doc, "indices": indices.iter().map(ToString::to_string).collect::<Vec<_>>() }))
            .collect::<Vec<_>>();
            cases.push(json!({"doc": page_graph(1), "indices": ["1"]}));
            // A direct filespec on the deleted page must fail closed.
            if function == "deletePages" {
                let mut direct = page_graph(2);
                direct["nodes"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!(["5", "fileSpec"]));
                direct["edges"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!(["3", "directAf", "5"]));
                cases.push(json!({"doc": direct, "indices": ["1"]}));
                cases.push(json!({"doc": parent_tree_only_graph(false), "indices": ["1"]}));
                cases.push(json!({"doc": parent_tree_only_graph(true), "indices": ["1"]}));
                cases.push(malformed_k_fallback_fixture());
                cases.push(json!({"doc": shared_file_graph(), "indices": ["1"]}));
                cases.push(json!({"doc": link_destination_graph("3"), "indices": ["1"]}));
                cases.push(json!({"doc": link_destination_graph("4"), "indices": ["1"]}));
                cases.push(json!({"doc": link_goto_graph("3"), "indices": ["1"]}));
                cases.push(json!({"doc": link_goto_graph("4"), "indices": ["1"]}));
                cases.push(json!({"doc": link_destination_dict_graph("3"), "indices": ["1"]}));
                cases.push(json!({"doc": link_destination_dict_graph("4"), "indices": ["1"]}));
                cases.push(json!({"doc": link_named_destination_graph("3"), "indices": ["1"]}));
                cases.push(json!({"doc": link_named_destination_graph("4"), "indices": ["1"]}));
                cases.push(json!({"doc": mixed_field_graph(), "indices": ["1"]}));
                cases.push(json!({"doc": xfa_graph(), "indices": ["1"]}));
                cases.push(json!({"doc": outline_cycle_graph("next"), "indices": ["1"]}));
                cases.push(json!({"doc": outline_cycle_graph("first"), "indices": ["1"]}));
                cases.push(json!({"doc": self_parent_field_graph(), "indices": ["1"]}));
                cases.push(json!({"doc": kids_cycle_graph(), "indices": ["1"]}));
                cases.push(json!({"doc": removed_structure_alias_graph(), "indices": ["1"]}));
                cases.push(json!({"doc": nested_field_graph(), "indices": ["1"]}));
                cases.push(json!({"doc": inherited_structure_page_graph(), "indices": ["1"]}));
            }
            cases
        }
        "prunePages" | "pruneStruct" => vec![
            json!({"doc": page_graph(2), "removed": []}),
            json!({"doc": page_graph(2), "removed": ["3"]}),
            json!({"doc": page_graph(2), "removed": ["3", "4"]}),
            json!({"doc": parent_tree_only_graph(false), "removed": ["3"]}),
            json!({"doc": parent_tree_only_graph(true), "removed": ["3"]}),
            json!({"doc": {
                "nodes": [["1", "catalog"], ["2", "structRoot"], ["3", "structElem"], ["4", "page"]],
                "edges": [["1", "other", "2"], ["2", "k", "3"], ["3", "pg", "4"], ["2", "idTree", "3"]],
                "root": "1"
            }, "removed": ["4"]}),
            json!({"doc": {
                "nodes": [["1", "catalog"], ["2", "page"], ["3", "fileSpec"]],
                "edges": [["1", "kids", "2"], ["2", "directAf", "3"]],
                "root": "1"
            }, "removed": ["2"]}),
        ],
        "pageMap" => [
            vec![1],
            vec![2],
            vec![1, 2, 3],
            vec![3, 2, 1],
            vec![1, 3],
            vec![2, 3],
        ]
        .iter()
        .map(|v| selection(v))
        .collect(),
        "reachable" => vec![
            json!({"doc":graph(),"root":"1"}),
            json!({"doc":graph(),"root":"6"}),
        ],
        "reachAvoiding" => vec![
            json!({"doc":graph(),"root":"1","removed":["3"]}),
            json!({"doc":graph(),"root":"1","removed":["1"]}),
        ],
        "fileKept" => vec![
            json!({"doc":graph(),"removed":["3"],"file":"5"}),
            json!({"doc":graph(),"removed":["3","4"],"file":"5"}),
        ],
        "pruneFieldParents" => vec![
            json!({"doc":graph(),"fuel":"8","removed":["7"]}),
            json!({"doc":graph(),"fuel":"8","removed":["7","8"]}),
        ],
        "gc" => vec![json!({"doc":graph()})],
        "structForbidden" => vec![
            json!({"doc":graph(),"structureRoot":"1"}),
            json!({"doc":graph(),"structureRoot":"6"}),
        ],
        "targetRemoved" => vec![
            json!({"env":{"names":[],"objects":[]},"removed":["3"],"fuel":"128","dest":{"kind":"page","value":"3"}}),
            json!({"env":{"names":[["loop",{"kind":"name","value":"loop"}]],"objects":[]},"removed":[],"fuel":"128","dest":{"kind":"name","value":"loop"}}),
            json!({"env":{"names":[],"objects":[]},"removed":[],"fuel":"0","dest":{"kind":"page","value":"3"}}),
            destination_chain(127),
            destination_chain(129),
            destination_chain(130),
        ],
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "deletePages" | "extractPages" => Some(
            (1u8..=12, proptest::collection::vec(0u8..=13, 0..=6))
                .prop_map(|(count, indices)| {
                    json!({"doc": page_graph(count), "indices": indices.iter().map(ToString::to_string).collect::<Vec<_>>()})
                })
                .boxed(),
        ),
        "reachable" | "reachAvoiding" | "fileKept" | "pruneFieldParents"
        | "pruneStruct" | "prunePages" | "gc" | "structForbidden" => {
            let function = function.to_owned();
            Some((1u8..=12, any::<u16>(), proptest::collection::vec(3u8..=52, 0..6), 0u8..=52)
                .prop_map(move |(count, mask, ids, root)| {
                    let doc = varied_graph(count, mask);
                    let removed = ids.iter().map(ToString::to_string).collect::<Vec<_>>();
                    match function.as_str() {
                        "reachable" => json!({"doc": doc, "root": root.to_string()}),
                        "reachAvoiding" => json!({"doc": doc, "root": root.to_string(), "removed": removed}),
                        "fileKept" => json!({"doc": doc, "removed": removed, "file": "30"}),
                        "pruneFieldParents" => json!({"doc": doc, "fuel": root.to_string(), "removed": removed}),
                        "pruneStruct" | "prunePages" => json!({"doc": doc, "removed": removed}),
                        "gc" => json!({"doc": doc}),
                        _ => json!({"doc": doc, "structureRoot": root.to_string()}),
                    }
                }).boxed())
        }
        "targetRemoved" => Some((0u16..=160, 0u8..=32, any::<bool>())
            .prop_map(|(fuel, page, remove)| {
                let page = page.to_string();
                let removed = if remove { vec![page.clone()] } else { vec![] };
                json!({"env": {"names": [], "objects": []}, "removed": removed,
                    "fuel": fuel.to_string(), "dest": {"kind": "page", "value": page}})
            }).boxed()),
        "pageMap" => Some(
            (
                proptest::collection::btree_set(1u8..=16, 1..=16),
                any::<usize>(),
            )
                .prop_map(|(values, shift)| {
                    let mut values: Vec<_> = values.into_iter().collect();
                    let len = values.len();
                    values.rotate_left(shift % len);
                    selection(&values)
                })
                .boxed(),
        ),
        _ => {
            let cases = boundaries(function);
            if cases.is_empty() {
                None
            } else {
                Some(proptest::sample::select(cases).boxed())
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
    module: "Plugins.Pdf.WritePrune",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
