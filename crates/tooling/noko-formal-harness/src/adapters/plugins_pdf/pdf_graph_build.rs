//! Construction of synthetic PDF object graphs for relational checks.
//!
//! All input object dictionaries carry a stable identifier across lopdf's
//! renumbering. The graph representation deliberately rejects duplicate IDs
//! and missing edge endpoints instead of silently constructing another graph.
use std::collections::{BTreeMap, BTreeSet};

use lopdf::{Document, Object, ObjectId, dictionary};
use serde_json::Value;

use crate::adapter::AdapterError;

#[derive(Clone, Debug)]
pub struct Graph {
    pub nodes: Vec<(u64, String)>,
    pub edges: Vec<(u64, String, u64)>,
    pub root: u64,
}

fn nat(v: &Value) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v).map_err(|e| AdapterError::Decode(e.to_string()))
}

impl Graph {
    pub fn decode(value: &Value) -> Result<Self, AdapterError> {
        let array = |name: &str| {
            value
                .get(name)
                .and_then(Value::as_array)
                .ok_or_else(|| AdapterError::Decode(format!("missing graph {name}")))
        };
        let mut nodes = Vec::new();
        let mut ids = BTreeSet::new();
        for pair in array("nodes")? {
            let pair = pair
                .as_array()
                .filter(|v| v.len() == 2)
                .ok_or_else(|| AdapterError::Decode("invalid graph node".into()))?;
            let id = nat(&pair[0])?;
            let kind = pair[1]
                .as_str()
                .ok_or_else(|| AdapterError::Decode("invalid node kind".into()))?;
            if !ids.insert(id) {
                return Err(AdapterError::Decode("duplicate graph node".into()));
            }
            nodes.push((id, kind.to_owned()));
        }
        let mut edges = Vec::new();
        for edge in array("edges")? {
            let edge = edge
                .as_array()
                .filter(|v| v.len() == 3)
                .ok_or_else(|| AdapterError::Decode("invalid graph edge".into()))?;
            let (from, to) = (nat(&edge[0])?, nat(&edge[2])?);
            if !ids.contains(&from) || !ids.contains(&to) {
                return Err(AdapterError::Decode("graph edge endpoint missing".into()));
            }
            let label = edge[1]
                .as_str()
                .ok_or_else(|| AdapterError::Decode("invalid graph edge label".into()))?;
            edges.push((from, label.to_owned(), to));
        }
        let root = nat(value
            .get("root")
            .ok_or_else(|| AdapterError::Decode("missing graph root".into()))?)?;
        if !ids.contains(&root) {
            return Err(AdapterError::Decode("graph root missing".into()));
        }
        Ok(Self { nodes, edges, root })
    }
}

/// Construct the subset of graph shapes whose PDF encodings are unambiguous.
/// Other shapes are rejected until the associated fixture builders exist.
pub fn build(graph: &Graph) -> Result<Document, AdapterError> {
    let unique: BTreeSet<_> = graph.nodes.iter().map(|(id, _)| *id).collect();
    if unique.len() != graph.nodes.len() {
        return Err(AdapterError::Decode("duplicate graph node".into()));
    }
    if graph
        .edges
        .iter()
        .any(|(from, _, to)| !unique.contains(from) || !unique.contains(to))
    {
        return Err(AdapterError::Decode("graph edge endpoint missing".into()));
    }
    let mut doc = Document::with_version("1.7");
    let ids: BTreeMap<u64, ObjectId> = graph
        .nodes
        .iter()
        .map(|(id, _)| (*id, doc.new_object_id()))
        .collect();
    let kinds: BTreeMap<u64, &str> = graph
        .nodes
        .iter()
        .map(|(id, kind)| (*id, kind.as_str()))
        .collect();
    if kinds.get(&graph.root) != Some(&"catalog") {
        return Err(AdapterError::Decode("root is not a catalog".into()));
    }
    for (id, kind) in &graph.nodes {
        let id_num =
            i64::try_from(*id).map_err(|_| AdapterError::Decode("NokoId out of range".into()))?;
        let mut dict = dictionary! { "NokoId" => id_num, "NokoKind" => Object::Name(kind.as_bytes().to_vec()) };
        match kind.as_str() {
            "catalog" => dict.set("Type", Object::Name(b"Catalog".to_vec())),
            "pagesNode" => {
                dict.set("Type", Object::Name(b"Pages".to_vec()));
                dict.set("Kids", Vec::<Object>::new());
                dict.set("Count", 0);
            }
            "page" => {
                dict.set("Type", Object::Name(b"Page".to_vec()));
                dict.set("MediaBox", vec![0.into(), 0.into(), 100.into(), 100.into()]);
            }
            "annotWidget" => {
                dict.set("Type", Object::Name(b"Annot".to_vec()));
                dict.set("Subtype", Object::Name(b"Widget".to_vec()));
            }
            "annotFile" => {
                dict.set("Type", Object::Name(b"Annot".to_vec()));
                dict.set("Subtype", Object::Name(b"FileAttachment".to_vec()));
            }
            "annotLink" => {
                dict.set("Type", Object::Name(b"Annot".to_vec()));
                dict.set("Subtype", Object::Name(b"Link".to_vec()));
            }
            "fileSpec" => dict.set("Type", Object::Name(b"Filespec".to_vec())),
            "structElem" => dict.set("Type", Object::Name(b"StructElem".to_vec())),
            "structRoot" => dict.set("Type", Object::Name(b"StructTreeRoot".to_vec())),
            "outlineRoot" => dict.set("Type", Object::Name(b"Outlines".to_vec())),
            "gotoAction" => dict.set("S", Object::Name(b"GoTo".to_vec())),
            "field" | "outlineItem" | "nameNode" | "numberNode" | "other" => {}
            value if value.starts_with("destinationName:") => {}
            _ => {
                return Err(AdapterError::Decode(format!(
                    "unknown graph node kind {kind}"
                )));
            }
        }
        doc.objects.insert(ids[id], Object::Dictionary(dict));
    }
    for (from, label, to) in &graph.edges {
        let source_kind = kinds[from];
        if source_kind == "nameNode"
            && label == "names"
            && let Some(name) = kinds[to].strip_prefix("destinationName:")
        {
            let dict = doc
                .get_dictionary_mut(ids[from])
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            let mut names = dict
                .get(b"Names")
                .ok()
                .and_then(|v| v.as_array().ok())
                .cloned()
                .unwrap_or_default();
            names.extend([Object::string_literal(name), Object::Reference(ids[to])]);
            dict.set("Names", names);
            continue;
        }
        if label == "dest"
            && let Some(name) = kinds[to].strip_prefix("destinationName:")
        {
            let (key, _) = edge_key(source_kind, label)?;
            doc.get_dictionary_mut(ids[from])
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .set(key, Object::Name(name.as_bytes().to_vec()));
            continue;
        }
        if label == "malformedK" {
            if source_kind != "structRoot" || kinds[to] != "other" {
                return Err(AdapterError::Decode("invalid malformed K fixture".into()));
            }
            doc.get_dictionary_mut(ids[from])
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .set("K", 42);
            continue;
        }
        if source_kind == "numberNode" && label == "other" {
            let page = graph
                .edges
                .iter()
                .find_map(|(u, l, v)| {
                    (*u == *to && l == "pg" && kinds.get(v) == Some(&"page")).then_some(*v)
                })
                .ok_or_else(|| AdapterError::Decode("ParentTree element has no page".into()))?;
            let key = i64::try_from(page)
                .map_err(|_| AdapterError::Decode("StructParents out of range".into()))?;
            doc.get_dictionary_mut(ids[&page])
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .set("StructParents", key);
            // Place a compressed private marker on the page and reference it
            // from the orphaned element, as in the privacy regression.
            let mut stream = lopdf::Stream::new(
                lopdf::dictionary! {},
                b"NOKO_REMOVED_PAGE_PRIVATE_MARKER".repeat(20),
            );
            stream
                .compress()
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            let stream_id = doc.add_object(stream);
            doc.get_dictionary_mut(ids[&page])
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .set("Contents", stream_id);
            doc.get_dictionary_mut(ids[to])
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .set(
                    "K",
                    vec![Object::Dictionary(
                        lopdf::dictionary! { "Type" => "MCR", "Stm" => stream_id },
                    )],
                );
            let dict = doc
                .get_dictionary_mut(ids[from])
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            let mut nums = dict
                .get(b"Nums")
                .ok()
                .and_then(|v| v.as_array().ok())
                .cloned()
                .unwrap_or_default();
            nums.extend([
                Object::Integer(key),
                Object::Array(vec![Object::Reference(ids[to])]),
            ]);
            dict.set("Nums", nums);
            continue;
        }
        // A direct file specification has no object reference in /AF.  Keep
        // this distinct from an indirect /AF entry so the real pruning code
        // can exercise its unsupported-ownership error path.
        if label == "directAf" {
            let direct = doc
                .get_dictionary(ids[to])
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .clone();
            let dict = doc
                .get_dictionary_mut(ids[from])
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            let mut values = dict
                .get(b"AF")
                .ok()
                .and_then(|v| v.as_array().ok())
                .cloned()
                .unwrap_or_default();
            values.push(Object::Dictionary(direct));
            dict.set("AF", values);
            continue;
        }
        // PDF destinations to pages are arrays, not references to page
        // dictionaries. Keep the graph edge as the page identity so the
        // projection can observe the same target after serialization.
        if label == "dest" && kinds[to] == "page" {
            let (key, _) = edge_key(source_kind, label)?;
            let dict = doc
                .get_dictionary_mut(ids[from])
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            if dict.has(key) {
                return Err(AdapterError::Decode("duplicate scalar edge dest".into()));
            }
            dict.set(
                key,
                vec![Object::Reference(ids[to]), Object::Name(b"Fit".to_vec())],
            );
            continue;
        }
        let (key, array) = match (source_kind, label.as_str(), kinds[to]) {
            ("catalog", "other", "structRoot") => (&b"StructTreeRoot"[..], false),
            ("catalog", "other", "outlineRoot") => (&b"Outlines"[..], false),
            _ => edge_key(source_kind, label)?,
        };
        let dict = doc
            .get_dictionary_mut(ids[from])
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        if array {
            let mut values = dict
                .get(key)
                .ok()
                .and_then(|v| v.as_array().ok())
                .cloned()
                .unwrap_or_default();
            values.push(Object::Reference(ids[to]));
            dict.set(key, values);
        } else {
            if dict.has(key) {
                return Err(AdapterError::Decode(format!(
                    "duplicate scalar edge {label}"
                )));
            }
            dict.set(key, Object::Reference(ids[to]));
        }
    }
    for (id, kind) in &graph.nodes {
        if kind == "pagesNode" {
            let count = descendant_pages(graph, &kinds, *id);
            doc.get_dictionary_mut(ids[id])
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .set(
                    "Count",
                    i64::try_from(count)
                        .map_err(|_| AdapterError::Decode("too many pages".into()))?,
                );
        }
    }
    doc.trailer = dictionary! { "Root" => ids[&graph.root] };
    Ok(doc)
}

// A Pages /Count describes its own descendants, not every page in the document.
// Track visited nodes so malformed cyclic Kids graphs remain bounded.
fn descendant_pages(graph: &Graph, kinds: &BTreeMap<u64, &str>, root: u64) -> usize {
    let mut pending = vec![root];
    let mut visited = BTreeSet::new();
    let mut count = 0;
    while let Some(node) = pending.pop() {
        if !visited.insert(node) {
            continue;
        }
        match kinds.get(&node).copied() {
            Some("page") => count += 1,
            Some("pagesNode") => {
                pending.extend(graph.edges.iter().filter_map(|(from, label, to)| {
                    (*from == node && label == "kids").then_some(*to)
                }))
            }
            _ => {}
        }
    }
    count
}

pub fn edge_key(kind: &str, label: &str) -> Result<(&'static [u8], bool), AdapterError> {
    if kind.starts_with("destinationName:") && label == "dest" {
        return Ok((b"D", false));
    }
    Ok(match (kind, label) {
        ("catalog", "kids" | "pages") => (b"Pages", false),
        (_, "kids") => (b"Kids", true),
        (_, "parent") => (b"Parent", false),
        (_, "annots") => (b"Annots", true),
        (_, "af") => (b"AF", true),
        (_, "fs") => (b"FS", false),
        (_, "p") => (b"P", false),
        (_, "pg") => (b"Pg", false),
        (_, "k") => (b"K", true),
        (_, "obj") => (b"Obj", false),
        (_, "se") => (b"SE", false),
        ("gotoAction", "dest") => (b"D", false),
        ("other", "dest") => (b"D", false),
        (_, "dest") => (b"Dest", false),
        (_, "a") => (b"A", false),
        (_, "first") => (b"First", false),
        (_, "last") => (b"Last", false),
        (_, "next") => (b"Next", false),
        (_, "prev") => (b"Prev", false),
        (_, "names") => (b"Names", false),
        (_, "dests") => (b"Dests", false),
        (_, "parentTree") => (b"ParentTree", false),
        (_, "idTree") => (b"IDTree", false),
        (_, "acroForm") => (b"AcroForm", false),
        (_, "xfa") => (b"XFA", false),
        (_, "fields") => (b"Fields", true),
        (_, "other") => (b"NokoOther", true),
        _ => {
            return Err(AdapterError::Decode(format!(
                "unsupported graph edge {label}"
            )));
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn graph_identity_survives_serialization() {
        let input = json!({
            "nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "page"]],
            "edges": [["1", "kids", "2"], ["2", "kids", "3"], ["3", "parent", "2"]],
            "root": "1"
        });
        let graph = Graph::decode(&input).unwrap();
        let mut doc = build(&graph).unwrap();
        let mut bytes = Vec::new();
        doc.save_to(&mut bytes).unwrap();
        let projected = super::super::pdf_graph_project::project(&bytes).unwrap();
        assert_eq!(projected["nodes"].as_array().unwrap().len(), 3);
        assert_eq!(projected["edges"].as_array().unwrap().len(), 3);
        assert_eq!(projected["root"], "1");
    }

    #[test]
    fn preserves_other_edges_and_unreachable_nodes_are_omitted() {
        let input = json!({
            "nodes": [["1", "catalog"], ["2", "other"], ["3", "other"]],
            "edges": [["1", "other", "2"]],
            "root": "1"
        });
        let mut doc = build(&Graph::decode(&input).unwrap()).unwrap();
        let mut bytes = Vec::new();
        doc.save_to(&mut bytes).unwrap();
        let projected = super::super::pdf_graph_project::project(&bytes).unwrap();
        assert_eq!(
            projected["nodes"],
            json!([["1", "catalog"], ["2", "other"]])
        );
        assert_eq!(projected["edges"], json!([["1", "other", "2"]]));
    }

    #[test]
    fn build_rejects_invalid_graphs_constructed_without_decode() {
        let graph = Graph {
            nodes: vec![(1, "catalog".into()), (1, "page".into())],
            edges: vec![],
            root: 1,
        };
        assert!(build(&graph).is_err());
        let graph = Graph {
            nodes: vec![(1, "catalog".into())],
            edges: vec![(1, "kids".into(), 2)],
            root: 1,
        };
        assert!(build(&graph).is_err());
    }

    #[test]
    fn rejects_missing_edge_endpoint() {
        let input = json!({"nodes":[["1","catalog"]],"edges":[["1","kids","2"]],"root":"1"});
        assert!(Graph::decode(&input).is_err());
    }

    #[test]
    fn nested_pages_counts_include_only_descendants_and_terminate_on_cycles() {
        let input = json!({
            "nodes": [["1", "catalog"], ["2", "pagesNode"], ["3", "pagesNode"],
                      ["4", "page"], ["5", "page"]],
            "edges": [["1", "kids", "2"], ["2", "kids", "3"], ["2", "kids", "4"],
                      ["3", "kids", "5"], ["3", "kids", "2"]],
            "root": "1"
        });
        let graph = Graph::decode(&input).unwrap();
        let kinds = graph
            .nodes
            .iter()
            .map(|(id, kind)| (*id, kind.as_str()))
            .collect();
        assert_eq!(descendant_pages(&graph, &kinds, 2), 2);
        assert_eq!(descendant_pages(&graph, &kinds, 3), 2);
        let mut acyclic = graph.clone();
        acyclic.edges.pop();
        assert_eq!(descendant_pages(&acyclic, &kinds, 3), 1);
        let doc = build(&acyclic).unwrap();
        let counts: BTreeMap<_, _> = doc
            .objects
            .values()
            .filter_map(|object| {
                let dict = object.as_dict().ok()?;
                Some((
                    dict.get(b"NokoId").ok()?.as_i64().ok()?,
                    dict.get(b"Count").ok()?.as_i64().ok()?,
                ))
            })
            .collect();
        assert_eq!(counts.get(&2), Some(&2));
        assert_eq!(counts.get(&3), Some(&1));
    }
}
