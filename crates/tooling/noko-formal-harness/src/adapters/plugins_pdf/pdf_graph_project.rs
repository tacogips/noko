//! Recover stable synthetic identities from a serialized PDF.
use std::collections::{BTreeMap, BTreeSet};

use lopdf::{Document, Object, ObjectId};
use serde_json::{Value, json};

use crate::adapter::AdapterError;

fn references(object: &Object, output: &mut Vec<ObjectId>) {
    match object {
        Object::Reference(id) => output.push(*id),
        Object::Array(items) => items.iter().for_each(|v| references(v, output)),
        Object::Dictionary(dict) => dict.iter().for_each(|(_, v)| references(v, output)),
        Object::Stream(stream) => stream.dict.iter().for_each(|(_, v)| references(v, output)),
        _ => {}
    }
}

/// Return the reachable synthetic dictionaries and labelled edges.
/// Generated PDF infrastructure without a NokoId is traversed but omitted.
pub fn project(bytes: &[u8]) -> Result<Value, AdapterError> {
    project_with_page_tree(bytes, None)
}

/// Assign the newly created, unmarked Pages dictionary its abstract fresh ID.
pub fn project_with_page_tree(bytes: &[u8], fresh: Option<u64>) -> Result<Value, AdapterError> {
    let doc = Document::load_mem(bytes).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let root = doc
        .trailer
        .get(b"Root")
        .and_then(Object::as_reference)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut todo = vec![root];
    let mut visited = BTreeSet::new();
    while let Some(id) = todo.pop() {
        if visited.insert(id) {
            let obj = doc
                .get_object(id)
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            references(obj, &mut todo);
        }
    }
    let mut marked = BTreeMap::new();
    for id in &visited {
        if let Ok(dict) = doc.get_dictionary(*id)
            && let (Ok(n), Ok(kind)) = (
                dict.get(b"NokoId").and_then(Object::as_i64),
                dict.get(b"NokoKind").and_then(Object::as_name),
            )
        {
            let n = u64::try_from(n).map_err(|_| AdapterError::Rust("negative NokoId".into()))?;
            let kind = std::str::from_utf8(kind).map_err(|e| AdapterError::Rust(e.to_string()))?;
            if marked.values().any(|(existing, _)| *existing == n) {
                return Err(AdapterError::Rust("duplicate NokoId in output".into()));
            }
            marked.insert(*id, (n, kind.to_owned()));
        }
    }
    if let Some(fresh) = fresh {
        let page_tree = doc
            .get_dictionary(root)
            .and_then(|d| d.get(b"Pages"))
            .and_then(Object::as_reference)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        if !marked.contains_key(&page_tree) {
            if marked.values().any(|(id, _)| *id == fresh) {
                return Err(AdapterError::Rust(
                    "fresh page tree identity already exists".into(),
                ));
            }
            marked.insert(page_tree, (fresh, "pagesNode".into()));
        }
    }
    let mut nodes: Vec<Value> = marked
        .values()
        .map(|(n, k)| json!([n.to_string(), k]))
        .collect();
    nodes.sort_by_key(Value::to_string);
    let mut edges = Vec::new();
    const LABELS: &[&str] = &[
        "kids",
        "parent",
        "annots",
        "af",
        "fs",
        "p",
        "pg",
        "k",
        "obj",
        "se",
        "dest",
        "a",
        "first",
        "last",
        "next",
        "prev",
        "names",
        "dests",
        "parentTree",
        "idTree",
        "acroForm",
        "fields",
        "other",
    ];
    for (id, (source, kind)) in &marked {
        let dict = doc
            .get_dictionary(*id)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        for label in LABELS {
            if kind == "catalog" && *label == "kids" && fresh.is_some() {
                continue;
            }
            let (key, _) = super::pdf_graph_build::edge_key(kind, label)?;
            let keys: Vec<&[u8]> = match (kind.as_str(), *label) {
                ("catalog", "other") => vec![key, b"StructTreeRoot", b"Outlines"],
                ("numberNode", "other") => vec![key, b"Nums"],
                _ => vec![key],
            };
            for key in keys {
                if let Ok(value) = dict.get(key) {
                    if *label == "dest"
                        && let Ok(name) = value.as_name()
                    {
                        for (target, target_kind) in marked.values() {
                            if target_kind
                                .strip_prefix("destinationName:")
                                .is_some_and(|key| key.as_bytes() == name)
                            {
                                edges.push(json!([source.to_string(), label, target.to_string()]));
                            }
                        }
                    }
                    let mut targets = Vec::new();
                    references(value, &mut targets);
                    for target in targets {
                        if let Some((target_id, _)) = marked.get(&target) {
                            edges.push(json!([source.to_string(), label, target_id.to_string()]));
                        }
                    }
                }
            }
        }
        if kind == "catalog"
            && fresh.is_some()
            && let Ok(Object::Reference(target)) = dict.get(b"Pages")
            && let Some((target_id, _)) = marked.get(target)
        {
            edges.push(json!([source.to_string(), "pages", target_id.to_string()]));
        }
    }
    let root_id = marked
        .get(&root)
        .ok_or_else(|| AdapterError::Rust("catalog missing NokoId".into()))?
        .0;
    Ok(json!({"nodes":nodes,"edges":edges,"root":root_id.to_string()}))
}
