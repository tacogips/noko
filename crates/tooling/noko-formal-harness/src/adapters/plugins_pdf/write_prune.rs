//! Relational checks against PDF write operations.
use std::collections::BTreeSet;

use noko_plugin_pdf_core::{
    Limits,
    load::{load_document, page_ids},
};
use serde_json::{Value, json};

use super::pdf_graph_build::{Graph, build};
use super::pdf_graph_project::project_with_page_tree;
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};

macro_rules! page_helper {
    ($function:literal) => {
        AdapterEntry {
            module: "Plugins.Pdf.WritePrune",
            function: $function,
            kind: AdapterKind::Exempt(Exemption::ModelHelper {
                covered_by: "deletePages",
            }),
        }
    };
}

pub const ENTRIES: &[AdapterEntry] = &[
    page_helper!("reachable"),
    page_helper!("reachAvoiding"),
    page_helper!("targetRemoved"),
    page_helper!("fileKept"),
    page_helper!("pruneFieldParents"),
    page_helper!("pruneStruct"),
    page_helper!("structForbidden"),
    page_helper!("prunePages"),
    page_helper!("gc"),
    AdapterEntry {
        module: "Plugins.Pdf.WritePrune",
        function: "pageMap",
        kind: AdapterKind::Relational {
            call: page_map,
            relation: same,
            why: "Page mapping is observed from the page order after the public extract operation.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.WritePrune",
        function: "deletePages",
        kind: AdapterKind::Relational {
            call: delete_pages,
            relation: graph_relation,
            why: "PDF page deletion is observed through the public API and projected by stable NokoId.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.WritePrune",
        function: "extractPages",
        kind: AdapterKind::Relational {
            call: extract_pages,
            relation: graph_relation,
            why: "PDF page extraction is observed through the public API and projected by stable NokoId.",
        },
    },
];

// The shared KnownDivergence adapter falls back to literal JSON equality when
// its predicate does not apply. Graphs need the relational comparison in both
// cases, so keep the narrowly scoped dispositions alongside that comparison.
struct KnownDivergence {
    finding: &'static str,
    applies: fn(&Value) -> bool,
    relation: fn(&Value, &Value) -> bool,
}

const KNOWN_DIVERGENCES: &[KnownDivergence] = &[
    KnownDivergence {
        finding: "P9-DIV-PDF-STRUCT-INDIRECT",
        applies: is_indirect_id_tree_fixture,
        relation: indirect_id_tree_relation,
    },
    KnownDivergence {
        finding: "P9-DIV-PDF-OUTLINE-CYCLE",
        applies: is_outline_cycle_fixture,
        relation: outline_cycle_relation,
    },
];

// Limit the temporary disposition to the two generated self-cycle fixtures.
fn is_outline_cycle_fixture(input: &Value) -> bool {
    let cases = crate::r#gen::plugins_pdf::write_prune::boundaries("deletePages");
    cases.iter().any(|case| {
        case == input
            && ["first", "next"].iter().any(|label| {
                case["doc"]["edges"]
                    .as_array()
                    .is_some_and(|edges| edges.iter().any(|edge| edge == &json!(["6", label, "6"])))
            })
    })
}

fn outline_cycle_relation(actual: &Value, expected: &Value) -> bool {
    // D-P9-PDFW-BRIDGE: the Lean outline walk now threads Rust's visited set,
    // so both graphs must be identical. The only remaining difference is
    // that Rust warns about the cyclic branch and the model emits no outline
    // warnings.
    if actual["warnings"] != true || expected["warnings"] != false {
        return false;
    }
    let mut normalized = expected.clone();
    normalized["warnings"] = json!(true);
    same_graph(actual, &normalized)
}

fn graph_relation(input: &Value, actual: &Value, expected: &Value) -> bool {
    if is_malformed_k_fallback_fixture(input) {
        return same_graph(actual, expected);
    }
    if let Some(divergence) = KNOWN_DIVERGENCES.iter().find(|d| (d.applies)(input)) {
        debug_assert!(!divergence.finding.is_empty());
        return (divergence.relation)(actual, expected);
    }
    same_graph(actual, expected)
}

fn is_indirect_id_tree_fixture(input: &Value) -> bool {
    input == &indirect_id_tree_fixture()
}

// This is a retired divergence: both outputs must still compare equal.
fn is_malformed_k_fallback_fixture(input: &Value) -> bool {
    input == &crate::r#gen::plugins_pdf::write_prune::malformed_k_fallback_fixture()
}

fn indirect_id_tree_relation(actual: &Value, expected: &Value) -> bool {
    // The model drops a valid IDTree; Rust prunes it precisely. Compare
    // both complete outputs rather than accepting arbitrary differences.
    let rust = json!({"doc": {
            "nodes": [["1","catalog"],["4","page"],["5","structRoot"],
                ["6","numberNode"],["8","outlineRoot"],["9","outlineItem"],
                ["10","nameNode"],["11","structElem"],["12","pagesNode"]],
            "edges": [["1","other","5"],["1","other","8"],["1","pages","12"],
                ["4","parent","12"],["5","k","11"],["5","parentTree","6"],
                ["5","idTree","10"],["8","first","9"],["8","last","9"],
                ["9","parent","8"],["11","pg","4"],["12","kids","4"]],
            "root":"1"}, "warnings":false});
    let lean = json!({"doc": {
            "nodes": [["1","catalog"],["4","page"],["8","outlineRoot"],
                ["9","outlineItem"],["12","pagesNode"]],
            "edges": [["1","other","8"],["1","pages","12"],["12","kids","4"],
                ["4","parent","12"],["8","first","9"],["8","last","9"],
                ["9","parent","8"]], "root":"1"}, "warnings":true});
    same_graph(actual, &rust) && same_graph(expected, &lean)
}

fn indirect_id_tree_fixture() -> Value {
    json!({"doc": {
        "nodes": [["1","catalog"],["2","pagesNode"],["3","page"],["4","page"],
            ["5","structRoot"],["6","numberNode"],["7","structElem"],
            ["8","outlineRoot"],["9","outlineItem"],["10","nameNode"],["11","structElem"]],
        "edges": [["1","kids","2"],["2","kids","3"],["2","kids","4"],
            ["3","parent","2"],["4","parent","2"],["1","other","5"],
            ["5","parentTree","6"],["5","k","11"],["11","pg","4"],
            ["6","other","7"],["7","pg","3"],["1","other","8"],
            ["8","first","9"],["8","last","9"],["9","parent","8"],
            ["9","se","7"],["5","idTree","10"]], "root":"1"}, "indices":["1"]})
}

fn same_graph(actual: &Value, expected: &Value) -> bool {
    let page_order = |value: &Value| -> Vec<Value> {
        value
            .get("doc")
            .and_then(|v| v.get("edges"))
            .and_then(Value::as_array)
            .map(|edges| {
                edges
                    .iter()
                    .filter(|edge| edge.get(1).and_then(Value::as_str) == Some("kids"))
                    .cloned()
                    .collect()
            })
            .unwrap_or_default()
    };
    if page_order(actual) != page_order(expected) {
        return false;
    }
    let mut a = actual.clone();
    let mut b = expected.clone();
    for value in [&mut a, &mut b] {
        for key in ["nodes", "edges"] {
            if let Some(items) = value
                .get_mut("doc")
                .and_then(|v| v.get_mut(key))
                .and_then(Value::as_array_mut)
            {
                items.sort_by_key(Value::to_string);
            }
        }
    }
    a == b
}

fn delete_pages(input: &Value) -> Result<Value, AdapterError> {
    run_pages(input, false)
}

fn extract_pages(input: &Value) -> Result<Value, AdapterError> {
    run_pages(input, true)
}

fn run_pages(input: &Value, extract: bool) -> Result<Value, AdapterError> {
    let graph = Graph::decode(
        input
            .get("doc")
            .ok_or_else(|| AdapterError::Decode("missing doc".into()))?,
    )?;
    if graph.nodes.len() > 48 {
        return Err(AdapterError::Decode("graph exceeds 48 nodes".into()));
    }
    let fresh = graph
        .nodes
        .iter()
        .map(|(id, _)| *id)
        .chain(graph.edges.iter().flat_map(|(u, _, v)| [*u, *v]))
        .chain([graph.root])
        .max()
        .unwrap_or(0)
        .checked_add(1)
        .ok_or_else(|| AdapterError::Decode("fresh id overflow".into()))?;
    let indices = input
        .get("indices")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("missing indices".into()))?
        .iter()
        .map(|value| {
            crate::canon::decode_u64(value)
                .map_err(|e| AdapterError::Decode(e.to_string()))
                .and_then(|v| u32::try_from(v).map_err(|e| AdapterError::Decode(e.to_string())))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let mut doc = build(&graph)?;
    // The abstract empty document has no page-tree node. PDF syntax requires
    // one even when it contains zero pages; add it only for this exact shape.
    if graph.nodes.len() == 1 && graph.edges.is_empty() && graph.nodes[0].1 == "catalog" {
        let root = doc
            .trailer
            .get(b"Root")
            .and_then(lopdf::Object::as_reference)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let pages = doc.add_object(lopdf::dictionary! {
            "Type" => "Pages", "Kids" => Vec::<lopdf::Object>::new(), "Count" => 0
        });
        doc.get_dictionary_mut(root)
            .map_err(|e| AdapterError::Rust(e.to_string()))?
            .set("Pages", pages);
    }
    let mut bytes = Vec::new();
    doc.save_to(&mut bytes)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let limits = Limits::default();
    let loaded = match load_document(&bytes, &limits, None, false) {
        Ok(doc) => doc,
        Err(error) => {
            return Ok(json!({"error": noko_plugin_pdf_core::error::kind_name(error.kind)}));
        }
    };
    let result = if extract {
        noko_plugin_pdf_write::extract_pages_with_warnings(loaded, &indices, &limits)
    } else {
        noko_plugin_pdf_write::delete_pages_with_warnings(loaded, &indices, &limits)
    };
    match result {
        Ok(result) => Ok(
            json!({"doc": project_with_page_tree(&result.output, Some(fresh))?, "warnings": !result.warnings.is_empty()}),
        ),
        Err(error) => Ok(json!({"error": noko_plugin_pdf_core::error::kind_name(error.kind)})),
    }
}

fn same(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}

fn page_map(input: &Value) -> Result<Value, AdapterError> {
    let values = input
        .get("kept")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("missing kept pages".into()))?;
    let kept = values
        .iter()
        .map(|value| {
            crate::canon::decode_u64(value).map_err(|e| AdapterError::Decode(e.to_string()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let unique: BTreeSet<_> = kept.iter().copied().collect();
    if kept.is_empty()
        || unique.len() != kept.len()
        || unique.contains(&0)
        || unique.last().copied().unwrap_or(0) > 46
    {
        return Err(AdapterError::Decode(
            "pageMap expects distinct page indices in 1..=46".into(),
        ));
    }
    let count = *unique
        .last()
        .ok_or_else(|| AdapterError::Decode("empty page selection".into()))?;
    let mut graph = Graph {
        nodes: vec![(1, "catalog".into()), (2, "pagesNode".into())],
        edges: vec![(1, "kids".into(), 2)],
        root: 1,
    };
    for page in 1..=count {
        graph.nodes.push((page + 2, "page".into()));
        graph.edges.push((2, "kids".into(), page + 2));
        graph.edges.push((page + 2, "parent".into(), 2));
    }
    let mut doc = build(&graph)?;
    let mut bytes = Vec::new();
    doc.save_to(&mut bytes)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let limits = Limits::default();
    let loaded = load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let pages = kept
        .iter()
        .map(|n| u32::try_from(*n).map_err(|e| AdapterError::Decode(e.to_string())))
        .collect::<Result<Vec<_>, _>>()?;
    let result = noko_plugin_pdf_write::extract_pages_with_warnings(loaded, &pages, &limits)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mapped = project_page_map(&result.output, &limits)?;

    // Split ranges and reorder must preserve the same caller-provided order as
    // extraction. Exercise the public APIs on independent copies of the input.
    let loaded = load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let split =
        noko_plugin_pdf_write::split_ranges_with_warnings(loaded, vec![pages.clone()], &limits)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let split_bytes = split
        .output
        .first()
        .ok_or_else(|| AdapterError::Rust("split produced no output".into()))?;
    if project_page_map(split_bytes, &limits)? != mapped {
        return Err(AdapterError::Rust(
            "split page order differs from extraction".into(),
        ));
    }
    if kept.len() as u64 == count {
        let loaded = load_document(&bytes, &limits, None, false)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let reordered = noko_plugin_pdf_write::reorder(loaded, &pages, &limits)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        if project_page_map(&reordered, &limits)? != mapped {
            return Err(AdapterError::Rust(
                "reordered page order differs from extraction".into(),
            ));
        }
    }
    Ok(json!(mapped))
}

fn project_page_map(bytes: &[u8], limits: &Limits) -> Result<Vec<Value>, AdapterError> {
    let output =
        load_document(bytes, limits, None, false).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut mapped = Vec::new();
    for (position, id) in page_ids(&output).iter().enumerate() {
        let dict = output
            .doc
            .get_dictionary(*id)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let old = dict
            .get(b"NokoId")
            .and_then(lopdf::Object::as_i64)
            .map_err(|e| AdapterError::Rust(e.to_string()))?
            - 2;
        mapped.push(json!([old.to_string(), (position + 1).to_string()]));
    }
    Ok(mapped)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_link_destinations_follow_removed_pages() {
        let fixtures = crate::r#gen::plugins_pdf::write_prune::boundaries("deletePages");
        let links: Vec<_> = fixtures
            .iter()
            .filter(|input| {
                input["doc"]["nodes"].as_array().is_some_and(|nodes| {
                    nodes.iter().any(|node| node == &json!(["5", "annotLink"]))
                        && !nodes.iter().any(|node| node == &json!(["6", "gotoAction"]))
                        && !nodes.iter().any(|node| node == &json!(["6", "other"]))
                })
            })
            .collect();
        assert_eq!(links.len(), 2);
        for (input, target) in links.into_iter().zip(["3", "4"]) {
            let graph = Graph::decode(&input["doc"]).unwrap();
            let doc = build(&graph).unwrap();
            let annotation = doc
                .objects
                .values()
                .find_map(|object| {
                    let dict = object.as_dict().ok()?;
                    (dict.get(b"NokoId").ok()?.as_i64().ok()? == 5).then_some(dict)
                })
                .unwrap();
            assert!(annotation.get(b"Dest").unwrap().as_array().is_ok());
            let output = delete_pages(input).unwrap();
            let has_destination = output["doc"]["edges"]
                .as_array()
                .unwrap()
                .iter()
                .any(|edge| edge == &json!(["5", "dest", target]));
            assert_eq!(has_destination, target == "4", "{output}");
        }
    }

    #[test]
    fn goto_action_d_destinations_follow_removed_pages() {
        let fixtures = crate::r#gen::plugins_pdf::write_prune::boundaries("deletePages");
        let links: Vec<_> = fixtures
            .iter()
            .filter(|input| {
                input["doc"]["nodes"].as_array().is_some_and(|nodes| {
                    nodes.iter().any(|node| node == &json!(["6", "gotoAction"]))
                })
            })
            .collect();
        assert_eq!(links.len(), 2);
        for (input, target) in links.into_iter().zip(["3", "4"]) {
            let graph = Graph::decode(&input["doc"]).unwrap();
            let doc = build(&graph).unwrap();
            let action = doc
                .objects
                .values()
                .find_map(|object| {
                    let dict = object.as_dict().ok()?;
                    (dict.get(b"NokoId").ok()?.as_i64().ok()? == 6).then_some(dict)
                })
                .unwrap();
            assert_eq!(action.get(b"S").unwrap().as_name().unwrap(), b"GoTo");
            assert!(action.get(b"D").unwrap().as_array().is_ok());
            let output = delete_pages(input).unwrap();
            let has_action = output["doc"]["edges"]
                .as_array()
                .unwrap()
                .iter()
                .any(|edge| edge == &json!(["5", "a", "6"]));
            assert_eq!(has_action, target == "4", "{output}");
        }
    }

    #[test]
    fn destination_dictionary_d_follows_removed_pages() {
        let fixtures = crate::r#gen::plugins_pdf::write_prune::boundaries("deletePages");
        let links: Vec<_> = fixtures
            .iter()
            .filter(|input| {
                input["doc"]["nodes"].as_array().is_some_and(|nodes| {
                    nodes.iter().any(|node| node == &json!(["6", "other"]))
                        && nodes.iter().any(|node| node == &json!(["5", "annotLink"]))
                        && !nodes.iter().any(|node| node == &json!(["7", "nameNode"]))
                })
            })
            .collect();
        assert_eq!(links.len(), 2);
        for (input, target) in links.into_iter().zip(["3", "4"]) {
            let graph = Graph::decode(&input["doc"]).unwrap();
            let doc = build(&graph).unwrap();
            let dest = doc
                .objects
                .values()
                .find_map(|object| {
                    let dict = object.as_dict().ok()?;
                    (dict.get(b"NokoId").ok()?.as_i64().ok()? == 6).then_some(dict)
                })
                .unwrap();
            assert!(dest.get(b"D").unwrap().as_array().is_ok());
            let output = delete_pages(input).unwrap();
            let has_dest = output["doc"]["edges"]
                .as_array()
                .unwrap()
                .iter()
                .any(|edge| edge == &json!(["5", "dest", "6"]));
            assert_eq!(has_dest, target == "4", "{output}");
        }
    }

    #[test]
    fn named_destinations_follow_removed_pages() {
        let fixtures = crate::r#gen::plugins_pdf::write_prune::boundaries("deletePages");
        let links: Vec<_> = fixtures
            .iter()
            .filter(|input| {
                input["doc"]["nodes"].as_array().is_some_and(|nodes| {
                    nodes
                        .iter()
                        .any(|node| node == &json!(["8", "destinationName:chapter"]))
                })
            })
            .collect();
        assert_eq!(links.len(), 2);
        for (input, target) in links.into_iter().zip(["3", "4"]) {
            let output = delete_pages(input).unwrap();
            let has_dest = output["doc"]["edges"]
                .as_array()
                .unwrap()
                .iter()
                .any(|edge| edge == &json!(["5", "dest", "8"]));
            assert_eq!(has_dest, target == "4", "{output}");
        }
    }

    #[test]
    fn outline_cycle_disposition_checks_privacy_warning_and_remaining_graph() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Plugins.Pdf.WritePrune.jsonl");
        let vectors = std::fs::read_to_string(path).unwrap();
        let cases: Vec<Value> = vectors
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .filter(|v: &Value| is_outline_cycle_fixture(&v["request"]["args"]))
            .collect();
        assert_eq!(cases.len(), 2);
        for case in cases {
            let input = &case["request"]["args"];
            let expected = &case["expected"];
            let actual = delete_pages(input).unwrap();
            assert!(graph_relation(input, &actual, expected), "{actual}");
            let mut changed = actual.clone();
            changed["warnings"] = json!(false);
            assert!(!graph_relation(input, &changed, expected));
            let mut changed = actual.clone();
            changed["doc"]["edges"]
                .as_array_mut()
                .unwrap()
                .push(json!(["6", "next", "6"]));
            assert!(!graph_relation(input, &changed, expected));
            let mut changed = actual.clone();
            changed["doc"]["nodes"]
                .as_array_mut()
                .unwrap()
                .push(json!(["3", "page"]));
            assert!(!graph_relation(input, &changed, expected));
            let mut changed = actual.clone();
            changed["doc"]["edges"]
                .as_array_mut()
                .unwrap()
                .push(json!(["5", "other", "4"]));
            assert!(!graph_relation(input, &changed, expected));
        }
    }

    #[test]
    fn indirect_id_tree_disposition_checks_both_complete_results() {
        let input = indirect_id_tree_fixture();
        assert_eq!(KNOWN_DIVERGENCES[0].finding, "P9-DIV-PDF-STRUCT-INDIRECT");
        assert!((KNOWN_DIVERGENCES[0].applies)(&input));
        let lean = json!({"doc": {
            "nodes": [["1","catalog"],["4","page"],["8","outlineRoot"],
                ["9","outlineItem"],["12","pagesNode"]],
            "edges": [["1","other","8"],["1","pages","12"],["12","kids","4"],
                ["4","parent","12"],["8","first","9"],["8","last","9"],
                ["9","parent","8"]], "root":"1"}, "warnings":true});
        let actual = delete_pages(&input).unwrap();
        assert!(graph_relation(&input, &actual, &lean));
        let mut changed_actual = actual.clone();
        changed_actual["warnings"] = json!(true);
        assert!(!graph_relation(&input, &changed_actual, &lean));
        let mut changed_lean = lean.clone();
        changed_lean["warnings"] = json!(false);
        assert!(!graph_relation(&input, &actual, &changed_lean));
        let mut other_input = input.clone();
        other_input["indices"] = json!(["2"]);
        assert!(!graph_relation(&other_input, &actual, &lean));
    }

    #[test]
    fn malformed_k_parent_tree_only_alias_falls_back_without_leaking() {
        // P9-DIV-PDF-STRUCT-FALLBACK: make /K malformed after graph building;
        // the model's IDTree fallback gives the same expected complete graph.
        let input = indirect_id_tree_fixture();
        let graph = Graph::decode(&input["doc"]).unwrap();
        let mut doc = build(&graph).unwrap();
        let root_id = doc
            .objects
            .iter()
            .find_map(|(id, object)| {
                let dict = object.as_dict().ok()?;
                (dict.get(b"NokoId").ok()?.as_i64().ok()? == 5).then_some(*id)
            })
            .unwrap();
        doc.get_dictionary_mut(root_id).unwrap().set("K", 42);
        let mut bytes = Vec::new();
        doc.save_to(&mut bytes).unwrap();
        let limits = Limits::default();
        let loaded = load_document(&bytes, &limits, None, false).unwrap();
        let output =
            noko_plugin_pdf_write::delete_pages_with_warnings(loaded, &[1], &limits).unwrap();
        let projected = json!({"doc": project_with_page_tree(&output.output, Some(12)).unwrap(),
            "warnings": !output.warnings.is_empty()});
        let lean = json!({"doc": {
            "nodes": [["1","catalog"],["4","page"],["8","outlineRoot"],
                ["9","outlineItem"],["12","pagesNode"]],
            "edges": [["1","other","8"],["1","pages","12"],["12","kids","4"],
                ["4","parent","12"],["8","first","9"],["8","last","9"],
                ["9","parent","8"]], "root":"1"}, "warnings":true});
        assert!(same_graph(&projected, &lean), "{projected}");
        let marker = b"NOKO_REMOVED_PAGE_PRIVATE_MARKER";
        assert!(
            !output
                .output
                .windows(marker.len())
                .any(|window| window == marker)
        );
        let result = load_document(&output.output, &limits, None, false).unwrap();
        for object in result.doc.objects.values() {
            if let lopdf::Object::Stream(stream) = object {
                let bytes = stream
                    .decompressed_content()
                    .unwrap_or_else(|_| stream.content.clone());
                assert!(!bytes.windows(marker.len()).any(|window| window == marker));
            }
        }
    }

    #[test]
    fn generated_malformed_k_fallback_disposition_is_relational_equality() {
        let input = crate::r#gen::plugins_pdf::write_prune::malformed_k_fallback_fixture();
        assert!(is_malformed_k_fallback_fixture(&input));
        let mut other = input.clone();
        other["indices"] = json!(["2"]);
        assert!(!is_malformed_k_fallback_fixture(&other));
        let expected = json!({"doc": {
            "nodes": [["1","catalog"],["4","page"],["8","outlineRoot"],
                ["9","outlineItem"],["13","pagesNode"]],
            "edges": [["1","other","8"],["1","pages","13"],["13","kids","4"],
                ["4","parent","13"],["8","first","9"],["8","last","9"],
                ["9","parent","8"]], "root":"1"}, "warnings":true});
        let actual = delete_pages(&input).unwrap();
        assert!(graph_relation(&input, &actual, &expected), "{actual}");
    }

    #[test]
    fn indirect_parent_tree_arrays_match_direct_after_deletion() {
        let mut input = indirect_id_tree_fixture();
        input["doc"]["edges"].as_array_mut().unwrap().pop();
        let graph = Graph::decode(&input["doc"]).unwrap();
        let expected = delete_pages(&input).unwrap();
        // This is the oracle result for the same abstract graph with direct arrays.
        let lean = json!({"doc": {
            "nodes": [["1","catalog"],["4","page"],["5","structRoot"],
                ["6","numberNode"],["8","outlineRoot"],["9","outlineItem"],
                ["11","structElem"],["12","pagesNode"]],
            "edges": [["1","other","5"],["5","parentTree","6"],["5","k","11"],
                ["11","pg","4"],["1","other","8"],["1","pages","12"],
                ["12","kids","4"],["4","parent","12"],["8","first","9"],
                ["8","last","9"],["9","parent","8"]],"root":"1"},"warnings":false});
        assert!(same_graph(&expected, &lean));
        for key in [b"Nums".as_slice(), b"Kids".as_slice()] {
            let mut doc = build(&graph).unwrap();
            let parent_tree = doc
                .objects
                .iter()
                .find_map(|(id, object)| {
                    let dict = object.as_dict().ok()?;
                    (dict.get(b"NokoId").ok()?.as_i64().ok()? == 6).then_some(*id)
                })
                .unwrap();
            let nums = doc
                .get_dictionary(parent_tree)
                .unwrap()
                .get(b"Nums")
                .unwrap()
                .clone();
            if key == b"Kids" {
                let child = doc.add_object(lopdf::dictionary! { "Nums" => nums });
                let children =
                    doc.add_object(lopdf::Object::Array(vec![lopdf::Object::Reference(child)]));
                let tree = doc.get_dictionary_mut(parent_tree).unwrap();
                tree.remove(b"Nums");
                tree.set("Kids", children);
            } else {
                let indirect = doc.add_object(nums);
                doc.get_dictionary_mut(parent_tree)
                    .unwrap()
                    .set("Nums", indirect);
            }
            let mut bytes = Vec::new();
            doc.save_to(&mut bytes).unwrap();
            let limits = Limits::default();
            let loaded = load_document(&bytes, &limits, None, false).unwrap();
            let result =
                noko_plugin_pdf_write::delete_pages_with_warnings(loaded, &[1], &limits).unwrap();
            let actual = json!({"doc": project_with_page_tree(&result.output, Some(12)).unwrap(),
                "warnings": !result.warnings.is_empty()});
            assert!(
                same_graph(&actual, &expected),
                "{}: {actual} != {expected}",
                String::from_utf8_lossy(key)
            );
        }
    }

    #[test]
    fn page_operations_project_fresh_tree_and_removed_page() {
        let doc = json!({
            "nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"], ["4", "page"]],
            "edges": [["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"], ["3", "parent", "2"], ["4", "parent", "2"]],
            "root": "1"
        });
        let expected = json!({"doc": {
            "nodes": [["1", "catalog"], ["3", "page"], ["5", "pagesNode"]],
            "edges": [["1", "pages", "5"], ["5", "kids", "3"], ["3", "parent", "5"]],
            "root": "1"
        }, "warnings": false});
        let deletion = delete_pages(&json!({"doc": doc, "indices": ["2"]})).unwrap();
        assert!(
            graph_relation(&Value::Null, &deletion, &expected),
            "{deletion}"
        );
        let extraction = extract_pages(&json!({"doc": doc, "indices": ["1"]})).unwrap();
        assert!(
            graph_relation(&Value::Null, &extraction, &expected),
            "{extraction}"
        );
    }

    #[test]
    fn direct_file_on_deleted_page_is_unsupported() {
        let doc = json!({
            "nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"], ["4", "page"], ["5", "fileSpec"]],
            "edges": [["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"], ["3", "parent", "2"], ["4", "parent", "2"], ["3", "directAf", "5"]],
            "root": "1"
        });
        assert_eq!(
            delete_pages(&json!({"doc": doc, "indices": ["1"]})).unwrap(),
            json!({"error": "unsupported"})
        );
    }

    #[test]
    fn parent_tree_only_outline_alias_cannot_keep_removed_page_content() {
        let fixtures = crate::r#gen::plugins_pdf::write_prune::boundaries("prunePages");
        for fixture in &fixtures[3..=4] {
            let graph = Graph::decode(&fixture["doc"]).unwrap();
            let mut doc = build(&graph).unwrap();
            let mut bytes = Vec::new();
            doc.save_to(&mut bytes).unwrap();
            let limits = Limits::default();
            let loaded = load_document(&bytes, &limits, None, false).unwrap();
            let result =
                noko_plugin_pdf_write::delete_pages_with_warnings(loaded, &[1], &limits).unwrap();
            let warnings = !result.warnings.is_empty();
            let output = result.output;
            let marker = b"NOKO_REMOVED_PAGE_PRIVATE_MARKER";
            assert!(!output.windows(marker.len()).any(|window| window == marker));
            let output_doc = load_document(&output, &limits, None, false).unwrap();
            for object in output_doc.doc.objects.values() {
                if let lopdf::Object::Stream(stream) = object {
                    let data = stream
                        .decompressed_content()
                        .unwrap_or_else(|_| stream.content.clone());
                    assert!(!data.windows(marker.len()).any(|window| window == marker));
                }
            }
            let projection = project_with_page_tree(&output, Some(12)).unwrap();
            println!(
                "IDTree fixture: {}, warnings: {warnings}, projection: {projection}",
                fixture["doc"]["edges"].to_string().contains("idTree")
            );
            assert!(
                !projection["edges"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|edge| edge[1] == "se" && edge[2] == "7"),
                "{projection}"
            );
        }
    }

    #[test]
    fn empty_document_selection_reaches_real_usage_error() {
        let doc = json!({"nodes":[["1", "catalog"]], "edges":[], "root":"1"});
        for indices in [json!([]), json!(["1"])] {
            let input = json!({"doc":doc,"indices":indices});
            assert_eq!(delete_pages(&input).unwrap(), json!({"error":"usage"}));
            assert_eq!(extract_pages(&input).unwrap(), json!({"error":"usage"}));
        }
    }

    #[test]
    fn page_map_observes_extracted_page_order() {
        let output = page_map(&json!({"kept": ["3", "1"]})).unwrap();
        assert_eq!(output, json!([["3", "1"], ["1", "2"]]));
    }

    #[test]
    fn page_map_rejects_duplicate_input() {
        assert!(page_map(&json!({"kept": ["1", "1"]})).is_err());
    }
}
