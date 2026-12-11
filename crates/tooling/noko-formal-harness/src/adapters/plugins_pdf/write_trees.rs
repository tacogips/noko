//! Outline promotion observed through the public PDF page-deletion API.
use std::collections::{BTreeMap, BTreeSet};

use lopdf::{Document, Object, ObjectId, dictionary};
use noko_plugin_pdf_core::{Limits, load::load_document};
use serde_json::{Value, json};

use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Pdf.WriteTrees",
        function: "pruneNumberTree",
        kind: AdapterKind::Relational {
            call: super::write_number_tree::prune,
            relation: |_, actual, expected| actual == expected,
            why: "ParentTree entries are projected after deleting pages through the public PDF API.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.WriteTrees",
        function: "recomputeNumberLimits",
        kind: AdapterKind::Relational {
            call: super::write_number_tree::limits,
            relation: |_, actual, expected| actual == expected,
            why: "ParentTree limits are projected after deletion through the public PDF API.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.WriteTrees",
        function: "pruneNameTree",
        kind: AdapterKind::Relational {
            call: prune_name_tree,
            relation: |_, actual, expected| actual == expected,
            why: "Destination names are projected after deleting the pages they reference.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.WriteTrees",
        function: "recomputeNameLimits",
        kind: AdapterKind::Relational {
            call: recompute_name_limits,
            relation: |_, actual, expected| actual == expected,
            why: "Name-tree limits are projected after the public PDF page-deletion API recomputes them.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.WriteTrees",
        function: "promoteOutline",
        kind: AdapterKind::Relational {
            call: promote_outline,
            relation: |_, actual, expected| actual == expected,
            why: "Outline promotion is observed after deleting the destination pages through the public PDF API.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.WriteTrees",
        function: "relink",
        kind: AdapterKind::Relational {
            call: relink,
            relation: |_, actual, expected| actual == expected,
            why: "Outline pointers and visible counts are projected after public page deletion.",
        },
    },
];

#[derive(Debug)]
struct Outline {
    id: u64,
    dest: Option<u64>,
    closed: bool,
    children: Vec<Outline>,
}

fn nat(v: &Value) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v).map_err(|e| AdapterError::Decode(e.to_string()))
}

fn decode(
    v: &Value,
    depth: usize,
    ids: &mut BTreeSet<u64>,
    pages: &mut BTreeSet<u64>,
) -> Result<Outline, AdapterError> {
    if depth > 8 || ids.len() >= 48 {
        return Err(AdapterError::Decode("outline exceeds domain caps".into()));
    }
    let id = nat(v
        .get("id")
        .ok_or_else(|| AdapterError::Decode("missing id".into()))?)?;
    if !ids.insert(id) {
        return Err(AdapterError::Decode("duplicate outline id".into()));
    }
    let dest = match v.get("dest") {
        Some(Value::Null) => None,
        Some(v) => Some(nat(v)?),
        None => return Err(AdapterError::Decode("missing destination".into())),
    };
    if let Some(page) = dest {
        pages.insert(page);
    }
    let closed = v
        .get("closed")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("missing closed flag".into()))?;
    let children = v
        .get("children")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("missing children".into()))?
        .iter()
        .map(|child| decode(child, depth + 1, ids, pages))
        .collect::<Result<_, _>>()?;
    Ok(Outline {
        id,
        dest,
        closed,
        children,
    })
}

fn encode_children(
    doc: &mut Document,
    parent: ObjectId,
    trees: &[Outline],
    pages: &BTreeMap<u64, ObjectId>,
) -> Result<(), AdapterError> {
    let ids: Vec<_> = trees.iter().map(|_| doc.new_object_id()).collect();
    for (index, (tree, id)) in trees.iter().zip(&ids).enumerate() {
        let marker = i64::try_from(tree.id)
            .map_err(|_| AdapterError::Decode("outline id too large".into()))?;
        let mut dict = dictionary! { "Title" => Object::string_literal("item"), "Parent" => parent, "NokoId" => marker, "NokoClosed" => tree.closed };
        if let Some(dest) = tree.dest {
            let n = i64::try_from(dest)
                .map_err(|_| AdapterError::Decode("destination id too large".into()))?;
            dict.set("NokoDest", n);
            dict.set(
                "Dest",
                vec![
                    Object::Reference(pages[&dest]),
                    Object::Name(b"Fit".to_vec()),
                ],
            );
        }
        if let Some(previous) = index.checked_sub(1).and_then(|i| ids.get(i)) {
            dict.set("Prev", *previous);
        }
        if let Some(next) = ids.get(index + 1) {
            dict.set("Next", *next);
        }
        if tree.closed && !tree.children.is_empty() {
            dict.set("Count", -1);
        }
        doc.objects.insert(*id, Object::Dictionary(dict));
        encode_children(doc, *id, &tree.children, pages)?;
    }
    if let (Some(first), Some(last)) = (ids.first(), ids.last()) {
        let dict = doc
            .get_dictionary_mut(parent)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        dict.set("First", *first);
        dict.set("Last", *last);
    }
    Ok(())
}

fn project_children(
    doc: &Document,
    parent: ObjectId,
    depth: usize,
    seen: &mut BTreeSet<ObjectId>,
) -> Result<Vec<Value>, AdapterError> {
    if depth > 8 {
        return Err(AdapterError::Rust("output outline depth exceeded".into()));
    }
    let parent = doc
        .get_dictionary(parent)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut current = parent
        .get(b"First")
        .ok()
        .and_then(|v| v.as_reference().ok());
    let mut result = Vec::new();
    while let Some(id) = current {
        if !seen.insert(id) {
            return Err(AdapterError::Rust("cyclic output outline".into()));
        }
        let dict = doc
            .get_dictionary(id)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let marker = dict
            .get(b"NokoId")
            .and_then(Object::as_i64)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let dest = dict
            .get(b"NokoDest")
            .ok()
            .and_then(|v| v.as_i64().ok())
            .map(|n| n.to_string());
        let stored_closed = match dict.get(b"NokoClosed") {
            Ok(Object::Boolean(value)) => *value,
            _ => return Err(AdapterError::Rust("missing outline closed flag".into())),
        };
        // PDF has no negative zero, so a leaf cannot encode the closed state.
        // For non-leaves, use the actual output Count rather than our marker.
        let closed = if dict.has(b"First") {
            dict.get(b"Count")
                .and_then(Object::as_i64)
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                < 0
        } else {
            stored_closed
        };
        result.push(json!({"id":marker.to_string(),"dest":dest,"closed":closed,"children":project_children(doc,id,depth+1,seen)?}));
        current = dict.get(b"Next").ok().and_then(|v| v.as_reference().ok());
    }
    Ok(result)
}

fn run_outline(
    trees: &[Value],
    removed: &BTreeSet<u64>,
) -> Result<(Document, ObjectId), AdapterError> {
    let mut page_keys = removed.clone();
    let mut ids = BTreeSet::new();
    let trees = trees
        .iter()
        .map(|tree| decode(tree, 0, &mut ids, &mut page_keys))
        .collect::<Result<Vec<_>, _>>()?;
    if page_keys.len() > 46 {
        return Err(AdapterError::Decode("too many pages".into()));
    }
    let mut doc = Document::with_version("1.7");
    let catalog = doc.new_object_id();
    let pages_root = doc.new_object_id();
    let outline_root = doc.new_object_id();
    let mut pages = BTreeMap::new();
    for key in &page_keys {
        pages.insert(*key, doc.new_object_id());
    }
    let kept_dummy = doc.new_object_id();
    let removed_dummy = doc.new_object_id();
    let all: Vec<_> = pages
        .values()
        .copied()
        .chain([kept_dummy, removed_dummy])
        .collect();
    for id in &all {
        doc.objects.insert(*id, Object::Dictionary(dictionary! { "Type" => "Page", "Parent" => pages_root, "MediaBox" => vec![0.into(),0.into(),100.into(),100.into()] }));
    }
    doc.objects.insert(pages_root, Object::Dictionary(dictionary! { "Type" => "Pages", "Kids" => all.iter().map(|id| Object::Reference(*id)).collect::<Vec<_>>(), "Count" => i64::try_from(all.len()).map_err(|e| AdapterError::Decode(e.to_string()))? }));
    doc.objects.insert(
        outline_root,
        Object::Dictionary(dictionary! { "Type" => "Outlines" }),
    );
    doc.objects.insert(
        catalog,
        Object::Dictionary(
            dictionary! { "Type" => "Catalog", "Pages" => pages_root, "Outlines" => outline_root },
        ),
    );
    doc.trailer = dictionary! { "Root" => catalog };
    encode_children(&mut doc, outline_root, &trees, &pages)?;
    let mut bytes = Vec::new();
    doc.save_to(&mut bytes)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let limits = Limits::default();
    let input = load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut indexes: Vec<u32> = page_keys
        .iter()
        .enumerate()
        .filter(|(_, key)| removed.contains(key))
        .map(|(i, _)| u32::try_from(i + 1).map_err(|e| AdapterError::Decode(e.to_string())))
        .collect::<Result<_, _>>()?;
    indexes.push(u32::try_from(all.len()).map_err(|e| AdapterError::Decode(e.to_string()))?);
    let output = noko_plugin_pdf_write::delete_pages_with_warnings(input, &indexes, &limits)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let output = load_document(&output.output, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let catalog = output
        .doc
        .trailer
        .get(b"Root")
        .and_then(Object::as_reference)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let outline = output
        .doc
        .get_dictionary(catalog)
        .and_then(|d| d.get(b"Outlines"))
        .and_then(Object::as_reference)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok((output.doc, outline))
}

fn promote_outline(input: &Value) -> Result<Value, AdapterError> {
    let removed = input
        .get("removed")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("missing removed pages".into()))?
        .iter()
        .map(nat)
        .collect::<Result<BTreeSet<_>, _>>()?;
    let tree = input
        .get("tree")
        .ok_or_else(|| AdapterError::Decode("missing tree".into()))?;
    let (doc, outline) = run_outline(std::slice::from_ref(tree), &removed)?;
    Ok(Value::Array(project_children(
        &doc,
        outline,
        0,
        &mut BTreeSet::new(),
    )?))
}

fn marker(doc: &Document, id: ObjectId) -> Result<String, AdapterError> {
    doc.get_dictionary(id)
        .and_then(|dict| dict.get(b"NokoId"))
        .and_then(Object::as_i64)
        .map(|id| id.to_string())
        .map_err(|error| AdapterError::Rust(error.to_string()))
}

fn link_marker(
    doc: &Document,
    dict: &lopdf::Dictionary,
    key: &[u8],
    root: ObjectId,
    parent: &Value,
) -> Result<Value, AdapterError> {
    match dict
        .get(key)
        .ok()
        .and_then(|value| value.as_reference().ok())
    {
        None => Ok(Value::Null),
        Some(id) if id == root => Ok(parent.clone()),
        Some(id) => Ok(Value::String(marker(doc, id)?)),
    }
}

fn project_links(
    doc: &Document,
    root: ObjectId,
    parent: &Value,
    current: ObjectId,
    seen: &mut BTreeSet<ObjectId>,
    result: &mut Vec<Value>,
) -> Result<(), AdapterError> {
    let container = doc
        .get_dictionary(current)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut next = container
        .get(b"First")
        .ok()
        .and_then(|v| v.as_reference().ok());
    while let Some(id) = next {
        if !seen.insert(id) {
            return Err(AdapterError::Rust("cyclic output outline".into()));
        }
        let dict = doc
            .get_dictionary(id)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let mut links = serde_json::Map::new();
        links.insert("id".into(), Value::String(marker(doc, id)?));
        for (name, key) in [
            ("parent", b"Parent".as_slice()),
            ("first", b"First"),
            ("last", b"Last"),
            ("prev", b"Prev"),
            ("next", b"Next"),
        ] {
            links.insert(name.into(), link_marker(doc, dict, key, root, parent)?);
        }
        let count = dict
            .get(b"Count")
            .ok()
            .and_then(|v| v.as_i64().ok())
            .unwrap_or(0);
        links.insert("count".into(), Value::String(count.to_string()));
        result.push(Value::Object(links));
        project_links(doc, root, parent, id, seen, result)?;
        next = dict.get(b"Next").ok().and_then(|v| v.as_reference().ok());
    }
    Ok(())
}

fn relink(input: &Value) -> Result<Value, AdapterError> {
    let trees = input
        .get("trees")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("missing trees".into()))?;
    let parent = input
        .get("parent")
        .ok_or_else(|| AdapterError::Decode("missing parent".into()))?;
    if !parent.is_null() {
        nat(parent)?;
    }
    let (doc, root) = run_outline(trees, &BTreeSet::new())?;
    let mut links = Vec::new();
    project_links(&doc, root, parent, root, &mut BTreeSet::new(), &mut links)?;
    Ok(Value::Array(links))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn removed_outline_promotes_its_kept_child() {
        let input = json!({"removed":["1"],"tree":{"id":"10","dest":"1","closed":false,"children":[{"id":"11","dest":"2","closed":true,"children":[]}]}});
        assert_eq!(
            promote_outline(&input).unwrap(),
            json!([{"id":"11","dest":"2","closed":true,"children":[]}])
        );
    }

    #[test]
    fn relink_observes_parent_siblings_and_visible_counts() {
        let input = json!({"parent":"9","trees":[
            {"id":"1","dest":null,"closed":true,"children":[
                {"id":"2","dest":null,"closed":false,"children":[]},
                {"id":"3","dest":null,"closed":false,"children":[]}
            ]},
            {"id":"4","dest":null,"closed":false,"children":[]}
        ]});
        assert_eq!(
            relink(&input).unwrap(),
            json!([
                {"id":"1","parent":"9","first":"2","last":"3","prev":null,"next":"4","count":"-2"},
                {"id":"2","parent":"1","first":null,"last":null,"prev":null,"next":"3","count":"0"},
                {"id":"3","parent":"1","first":null,"last":null,"prev":"2","next":null,"count":"0"},
                {"id":"4","parent":"9","first":null,"last":null,"prev":"1","next":null,"count":"0"}
            ])
        );
    }
}

// Construct direct dictionaries so that PDF identity is irrelevant to tree comparison.
fn name_tree_object(tree: &Value, depth: usize, nodes: &mut usize) -> Result<Object, AdapterError> {
    *nodes += 1;
    if depth > 8 || *nodes > 48 {
        return Err(AdapterError::Decode("name tree exceeds domain caps".into()));
    }
    match tree.get("kind").and_then(Value::as_str) {
        Some("leaf") => {
            let pairs = tree
                .get("pairs")
                .and_then(Value::as_array)
                .ok_or_else(|| AdapterError::Decode("missing name pairs".into()))?;
            let mut names = Vec::new();
            for pair in pairs {
                let pair = pair
                    .as_array()
                    .filter(|p| p.len() == 2)
                    .ok_or_else(|| AdapterError::Decode("invalid name pair".into()))?;
                let bytes = pair[0]
                    .as_array()
                    .ok_or_else(|| AdapterError::Decode("invalid name key".into()))?
                    .iter()
                    .map(|v| u8::try_from(nat(v)?).map_err(|e| AdapterError::Decode(e.to_string())))
                    .collect::<Result<Vec<_>, _>>()?;
                let value = i64::try_from(nat(&pair[1])?)
                    .map_err(|e| AdapterError::Decode(e.to_string()))?;
                names.push(Object::string_literal(bytes));
                names.push(Object::Integer(value));
            }
            Ok(Object::Dictionary(dictionary! { "Names" => names }))
        }
        Some("branch") => {
            let children = tree
                .get("children")
                .and_then(Value::as_array)
                .ok_or_else(|| AdapterError::Decode("missing name children".into()))?
                .iter()
                .map(|child| name_tree_object(child, depth + 1, nodes))
                .collect::<Result<Vec<_>, _>>()?;
            Ok(Object::Dictionary(dictionary! { "Kids" => children }))
        }
        _ => Err(AdapterError::Decode("invalid name tree kind".into())),
    }
}

fn project_name_tree(tree: &Object, depth: usize) -> Result<Value, AdapterError> {
    if depth > 8 {
        return Err(AdapterError::Rust("output name tree depth exceeded".into()));
    }
    let dict = tree
        .as_dict()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let key = |object: &Object| -> Result<Value, AdapterError> {
        let bytes = object
            .as_str()
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        Ok(Value::Array(
            bytes.iter().map(|b| Value::String(b.to_string())).collect(),
        ))
    };
    let limits = match dict.get(b"Limits") {
        Ok(value) => {
            let bounds = value
                .as_array()
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            if bounds.len() != 2 {
                return Err(AdapterError::Rust("invalid name limits".into()));
            }
            json!([key(&bounds[0])?, key(&bounds[1])?])
        }
        Err(_) => Value::Null,
    };
    if let Ok(names) = dict.get(b"Names") {
        let names = names
            .as_array()
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let mut pairs = Vec::new();
        for pair in names.as_chunks::<2>().0 {
            let value = pair[1]
                .as_i64()
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            pairs.push(json!([key(&pair[0])?, value.to_string()]));
        }
        Ok(json!({"kind":"leaf", "limits":limits, "pairs":pairs}))
    } else {
        let children = dict
            .get(b"Kids")
            .and_then(Object::as_array)
            .map_err(|e| AdapterError::Rust(e.to_string()))?
            .iter()
            .map(|child| project_name_tree(child, depth + 1))
            .collect::<Result<Vec<_>, _>>()?;
        Ok(json!({"kind":"branch", "limits":limits, "children":children}))
    }
}

fn recompute_name_limits(input: &Value) -> Result<Value, AdapterError> {
    let tree = input
        .get("tree")
        .ok_or_else(|| AdapterError::Decode("missing tree".into()))?;
    let tree = name_tree_object(tree, 0, &mut 0)?;
    let mut doc = Document::with_version("1.7");
    let catalog = doc.new_object_id();
    let pages_root = doc.new_object_id();
    let pages = [doc.new_object_id(), doc.new_object_id()];
    for page in pages {
        doc.objects.insert(page, Object::Dictionary(dictionary! { "Type" => "Page", "Parent" => pages_root, "MediaBox" => vec![0.into(), 0.into(), 100.into(), 100.into()] }));
    }
    doc.objects.insert(pages_root, Object::Dictionary(dictionary! { "Type" => "Pages", "Kids" => pages.into_iter().map(Object::Reference).collect::<Vec<_>>(), "Count" => 2 }));
    // P9-DIV-PDF-NAMETREES: check each historically affected category in the
    // same real deletion, and require all three projections to match Lean.
    doc.objects.insert(catalog, Object::Dictionary(dictionary! { "Type" => "Catalog", "Pages" => pages_root, "Names" => dictionary! { "JavaScript" => tree.clone(), "EmbeddedFiles" => tree.clone(), "AP" => tree } }));
    doc.trailer = dictionary! { "Root" => catalog };
    let mut bytes = Vec::new();
    doc.save_to(&mut bytes)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let limits = Limits::default();
    let input = load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let output = noko_plugin_pdf_write::delete_pages_with_warnings(input, &[2], &limits)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let output = load_document(&output.output, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let catalog = output
        .doc
        .trailer
        .get(b"Root")
        .and_then(Object::as_reference)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let names = output
        .doc
        .get_dictionary(catalog)
        .and_then(|d| d.get(b"Names"))
        .and_then(Object::as_dict)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let project = |key: &[u8]| {
        let tree = names
            .get(key)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        project_name_tree(tree, 0)
    };
    let javascript = project(b"JavaScript")?;
    if project(b"EmbeddedFiles")? != javascript || project(b"AP")? != javascript {
        return Err(AdapterError::Rust(
            "name tree categories have different limits".into(),
        ));
    }
    Ok(javascript)
}

fn name_destination_tree(
    tree: &Value,
    pages: &BTreeMap<u64, ObjectId>,
    depth: usize,
    nodes: &mut usize,
) -> Result<Object, AdapterError> {
    let mut object = name_tree_object(tree, depth, nodes)?;
    fn replace(object: &mut Object, pages: &BTreeMap<u64, ObjectId>) -> Result<(), AdapterError> {
        let dict = object
            .as_dict_mut()
            .map_err(|e| AdapterError::Decode(e.to_string()))?;
        if let Ok(Object::Array(names)) = dict.get_mut(b"Names") {
            for pair in names.as_chunks_mut::<2>().0 {
                let value = u64::try_from(
                    pair[1]
                        .as_i64()
                        .map_err(|e| AdapterError::Decode(e.to_string()))?,
                )
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
                pair[1] = Object::Array(vec![
                    Object::Reference(pages[&value]),
                    Object::Name(b"Fit".to_vec()),
                ]);
            }
        }
        if let Ok(Object::Array(kids)) = dict.get_mut(b"Kids") {
            for kid in kids {
                replace(kid, pages)?;
            }
        }
        Ok(())
    }
    replace(&mut object, pages)?;
    Ok(object)
}

fn prune_name_tree(input: &Value) -> Result<Value, AdapterError> {
    let tree = input
        .get("tree")
        .ok_or_else(|| AdapterError::Decode("missing tree".into()))?;
    let removed = input
        .get("removed")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("missing removed values".into()))?
        .iter()
        .map(nat)
        .collect::<Result<BTreeSet<_>, _>>()?;
    fn values(
        tree: &Value,
        out: &mut BTreeSet<u64>,
        depth: usize,
        nodes: &mut usize,
    ) -> Result<(), AdapterError> {
        *nodes += 1;
        if depth > 8 || *nodes > 48 {
            return Err(AdapterError::Decode("name tree exceeds domain caps".into()));
        }
        match tree.get("kind").and_then(Value::as_str) {
            Some("leaf") => {
                for pair in tree
                    .get("pairs")
                    .and_then(Value::as_array)
                    .ok_or_else(|| AdapterError::Decode("missing pairs".into()))?
                {
                    out.insert(nat(pair
                        .get(1)
                        .ok_or_else(|| AdapterError::Decode("invalid pair".into()))?)?);
                }
            }
            Some("branch") => {
                for child in tree
                    .get("children")
                    .and_then(Value::as_array)
                    .ok_or_else(|| AdapterError::Decode("missing children".into()))?
                {
                    values(child, out, depth + 1, nodes)?;
                }
            }
            _ => return Err(AdapterError::Decode("invalid tree".into())),
        }
        Ok(())
    }
    let mut ids = BTreeSet::new();
    values(tree, &mut ids, 0, &mut 0)?;
    if ids.len() > 46 {
        return Err(AdapterError::Decode("too many destination pages".into()));
    }
    let mut doc = Document::with_version("1.7");
    let catalog = doc.new_object_id();
    let root = doc.new_object_id();
    let sentinel = doc.new_object_id();
    let pages: BTreeMap<_, _> = ids.iter().map(|id| (*id, doc.new_object_id())).collect();
    let mut kids = vec![Object::Reference(sentinel)];
    doc.objects.insert(sentinel, Object::Dictionary(dictionary! {"Type" => "Page", "Parent" => root, "MediaBox" => vec![0.into(), 0.into(), 100.into(), 100.into()]}));
    let mut deletion = Vec::new();
    for (position, (value, page)) in pages.iter().enumerate() {
        let marker = i64::try_from(*value).map_err(|e| AdapterError::Decode(e.to_string()))?;
        doc.objects.insert(*page, Object::Dictionary(dictionary! {"Type" => "Page", "Parent" => root, "NokoValue" => marker, "MediaBox" => vec![0.into(), 0.into(), 100.into(), 100.into()]}));
        kids.push(Object::Reference(*page));
        if removed.contains(value) {
            deletion.push(
                u32::try_from(position + 2).map_err(|e| AdapterError::Decode(e.to_string()))?,
            );
        }
    }
    // Deleting a sentinel would leave an empty document; add a second harmless
    // page when no target is removed so the pruning pipeline still runs.
    if deletion.is_empty() {
        let extra = doc.new_object_id();
        doc.objects.insert(extra, Object::Dictionary(dictionary! {"Type" => "Page", "Parent" => root, "MediaBox" => vec![0.into(), 0.into(), 100.into(), 100.into()]}));
        kids.push(Object::Reference(extra));
        deletion.push(u32::try_from(kids.len()).map_err(|e| AdapterError::Decode(e.to_string()))?);
    }
    let count = i64::try_from(kids.len()).map_err(|e| AdapterError::Decode(e.to_string()))?;
    doc.objects.insert(
        root,
        Object::Dictionary(dictionary! {"Type" => "Pages", "Kids" => kids, "Count" => count}),
    );
    let preserve_empty_root = tree
        .get("pairs")
        .and_then(Value::as_array)
        .is_some_and(Vec::is_empty)
        || tree
            .get("children")
            .and_then(Value::as_array)
            .is_some_and(Vec::is_empty);
    let tree = name_destination_tree(tree, &pages, 0, &mut 0)?;
    doc.objects.insert(catalog, Object::Dictionary(dictionary! {"Type" => "Catalog", "Pages" => root, "Names" => dictionary! {"Dests" => tree}}));
    doc.trailer = dictionary! {"Root" => catalog};
    let mut bytes = Vec::new();
    doc.save_to(&mut bytes)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let limits = Limits::default();
    let loaded = load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let result = noko_plugin_pdf_write::delete_pages_with_warnings(loaded, &deletion, &limits)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let output = load_document(&result.output, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let catalog = output
        .doc
        .trailer
        .get(b"Root")
        .and_then(Object::as_reference)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let tree = output
        .doc
        .get_dictionary(catalog)
        .and_then(|d| d.get(b"Names"))
        .and_then(Object::as_dict)
        .and_then(|d| d.get(b"Dests"))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    fn project(
        tree: &Object,
        doc: &Document,
        depth: usize,
        preserve_empty_root: bool,
    ) -> Result<Option<Value>, AdapterError> {
        let dict = tree
            .as_dict()
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        if let Ok(Object::Array(names)) = dict.get(b"Names") {
            let mut pairs = Vec::new();
            for pair in names.as_chunks::<2>().0 {
                let key = pair[0]
                    .as_str()
                    .map_err(|e| AdapterError::Rust(e.to_string()))?;
                let dest = pair[1]
                    .as_array()
                    .map_err(|e| AdapterError::Rust(e.to_string()))?;
                let id = dest
                    .first()
                    .ok_or_else(|| AdapterError::Rust("empty destination".into()))?
                    .as_reference()
                    .map_err(|e| AdapterError::Rust(e.to_string()))?;
                let value = doc
                    .get_dictionary(id)
                    .and_then(|d| d.get(b"NokoValue"))
                    .and_then(Object::as_i64)
                    .map_err(|e| AdapterError::Rust(e.to_string()))?;
                pairs.push(json!([
                    key.iter().map(|b| b.to_string()).collect::<Vec<_>>(),
                    value.to_string()
                ]));
            }
            Ok((!pairs.is_empty() || depth > 0 || preserve_empty_root)
                .then(|| json!({"kind":"leaf", "pairs":pairs})))
        } else {
            let kids = dict
                .get(b"Kids")
                .and_then(Object::as_array)
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            let mut children = Vec::new();
            for kid in kids {
                if let Some(child) = project(kid, doc, depth + 1, preserve_empty_root)? {
                    children.push(child);
                }
            }
            Ok((!children.is_empty() || depth > 0 || preserve_empty_root)
                .then(|| json!({"kind":"branch", "children":children})))
        }
    }
    Ok(project(tree, &output.doc, 0, preserve_empty_root)?.unwrap_or(Value::Null))
}

#[cfg(test)]
mod name_limit_tests {
    use super::*;

    #[test]
    fn name_pruning_projects_surviving_destination_pages() {
        let input = json!({"tree":{"kind":"branch","children":[
            {"kind":"leaf","pairs":[[["65"],"1"]]},
            {"kind":"leaf","pairs":[[["90"],"2"]]}
        ]}, "removed":["1"]});
        assert_eq!(
            prune_name_tree(&input).unwrap(),
            json!({"kind":"branch","children":[
                {"kind":"leaf","pairs":[[["90"],"2"]]}
            ]})
        );
    }

    #[test]
    fn name_limits_are_observed_after_public_page_deletion() {
        let input = json!({"tree":{"kind":"branch","children":[
            {"kind":"leaf","pairs":[[["128"],"1"],[["255"],"2"]]}
        ]}});
        assert_eq!(
            recompute_name_limits(&input).unwrap(),
            json!({
                "kind":"branch", "limits":null, "children":[{
                    "kind":"leaf", "limits":[["128"],["255"]],
                    "pairs":[[["128"],"1"],[["255"],"2"]]
                }]
            })
        );
    }
}
