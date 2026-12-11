//! Observe ParentTree pruning and number limits through page deletion.
use crate::adapter::AdapterError;
use lopdf::{Document, Object, ObjectId, dictionary};
use noko_plugin_pdf_core::{Limits, load::load_document};
use serde_json::{Value, json};
use std::collections::BTreeSet;

fn nat(value: &Value) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(value).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn integer(value: u64) -> Result<i64, AdapterError> {
    i64::try_from(value).map_err(|e| AdapterError::Decode(e.to_string()))
}
// A key becomes StructParents and a value becomes NokoId. Both must uniquely
// identify a page and element for value-based model pruning to match the PDF.
fn validate_unique(
    tree: &Value,
    keys: &mut BTreeSet<u64>,
    values: &mut BTreeSet<u64>,
    depth: usize,
    nodes: &mut usize,
) -> Result<(), AdapterError> {
    *nodes += 1;
    if depth > 8 || *nodes > 48 {
        return Err(AdapterError::Decode(
            "number tree exceeds domain caps".into(),
        ));
    }
    match tree.get("kind").and_then(Value::as_str) {
        Some("leaf") => {
            for pair in tree
                .get("pairs")
                .and_then(Value::as_array)
                .ok_or_else(|| AdapterError::Decode("missing pairs".into()))?
            {
                let pair = pair
                    .as_array()
                    .filter(|p| p.len() == 2)
                    .ok_or_else(|| AdapterError::Decode("invalid pair".into()))?;
                if !keys.insert(nat(&pair[0])?) || !values.insert(nat(&pair[1])?) {
                    return Err(AdapterError::Decode(
                        "number tree keys and values must be unique".into(),
                    ));
                }
            }
        }
        Some("branch") => {
            for child in tree
                .get("children")
                .and_then(Value::as_array)
                .ok_or_else(|| AdapterError::Decode("missing children".into()))?
            {
                validate_unique(child, keys, values, depth + 1, nodes)?;
            }
        }
        _ => return Err(AdapterError::Decode("invalid number tree".into())),
    }
    Ok(())
}
#[allow(clippy::too_many_arguments)] // Carries the PDF fixture state through bounded recursion.
fn build(
    tree: &Value,
    doc: &mut Document,
    pages_root: ObjectId,
    structure: ObjectId,
    removed: &BTreeSet<u64>,
    pages: &mut Vec<ObjectId>,
    elements: &mut Vec<Object>,
    deletion: &mut Vec<u32>,
    depth: usize,
    nodes: &mut usize,
) -> Result<Object, AdapterError> {
    *nodes += 1;
    if depth > 8 || *nodes > 48 {
        return Err(AdapterError::Decode(
            "number tree exceeds domain caps".into(),
        ));
    }
    match tree.get("kind").and_then(Value::as_str) {
        Some("leaf") => {
            let mut nums = Vec::new();
            for pair in tree
                .get("pairs")
                .and_then(Value::as_array)
                .ok_or_else(|| AdapterError::Decode("missing pairs".into()))?
            {
                let pair = pair
                    .as_array()
                    .filter(|v| v.len() == 2)
                    .ok_or_else(|| AdapterError::Decode("invalid pair".into()))?;
                let key = nat(&pair[0])?;
                let value = nat(&pair[1])?;
                let page = doc.new_object_id();
                let element = doc.new_object_id();
                doc.objects.insert(page, Object::Dictionary(dictionary! {"Type" => "Page", "Parent" => pages_root, "StructParents" => integer(key)?, "MediaBox" => vec![0.into(),0.into(),100.into(),100.into()]}));
                doc.objects.insert(element, Object::Dictionary(dictionary! {"Type" => "StructElem", "S" => "P", "P" => structure, "Pg" => page, "NokoId" => integer(value)?}));
                pages.push(page);
                elements.push(Object::Reference(element));
                if removed.contains(&value) {
                    deletion.push(
                        u32::try_from(pages.len())
                            .map_err(|e| AdapterError::Decode(e.to_string()))?,
                    );
                }
                nums.extend([Object::Integer(integer(key)?), Object::Reference(element)]);
            }
            Ok(Object::Dictionary(dictionary! {"Nums" => nums}))
        }
        Some("branch") => {
            let mut kids = Vec::new();
            for child in tree
                .get("children")
                .and_then(Value::as_array)
                .ok_or_else(|| AdapterError::Decode("missing children".into()))?
            {
                kids.push(build(
                    child,
                    doc,
                    pages_root,
                    structure,
                    removed,
                    pages,
                    elements,
                    deletion,
                    depth + 1,
                    nodes,
                )?);
            }
            Ok(Object::Dictionary(dictionary! {"Kids" => kids}))
        }
        _ => Err(AdapterError::Decode("invalid number tree".into())),
    }
}
fn project(
    tree: &Object,
    doc: &Document,
    limits: bool,
    depth: usize,
    preserve_empty_root: bool,
) -> Result<Value, AdapterError> {
    if depth > 8 {
        return Err(AdapterError::Rust("output tree exceeds depth".into()));
    }
    let dict = tree
        .as_dict()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let bounds = match dict.get(b"Limits") {
        Ok(Object::Array(a)) if a.len() == 2 => json!([
            a[0].as_i64()
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .to_string(),
            a[1].as_i64()
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .to_string()
        ]),
        _ => Value::Null,
    };
    let mut result = serde_json::Map::new();
    if limits {
        result.insert("limits".into(), bounds);
    }
    if let Ok(Object::Array(nums)) = dict.get(b"Nums") {
        // The model represents an empty pruned root as none. Preserve empty
        // descendants so a failure to remove them remains observable.
        if !limits && depth == 0 && nums.is_empty() && !preserve_empty_root {
            return Ok(Value::Null);
        }
        let mut pairs = Vec::new();
        for pair in nums.as_chunks::<2>().0 {
            let key = pair[0]
                .as_i64()
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            let id = pair[1]
                .as_reference()
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            let value = doc
                .get_dictionary(id)
                .and_then(|d| d.get(b"NokoId"))
                .and_then(Object::as_i64)
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            pairs.push(json!([key.to_string(), value.to_string()]));
        }
        result.insert("kind".into(), json!("leaf"));
        result.insert("pairs".into(), json!(pairs));
    } else {
        let kids = dict
            .get(b"Kids")
            .and_then(Object::as_array)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        if !limits && depth == 0 && kids.is_empty() && !preserve_empty_root {
            return Ok(Value::Null);
        }
        let mut children = Vec::new();
        for kid in kids {
            children.push(project(kid, doc, limits, depth + 1, preserve_empty_root)?);
        }
        result.insert("kind".into(), json!("branch"));
        result.insert("children".into(), json!(children));
    }
    Ok(Value::Object(result))
}
fn run(input: &Value, with_limits: bool) -> Result<Value, AdapterError> {
    let tree = input
        .get("tree")
        .ok_or_else(|| AdapterError::Decode("missing tree".into()))?;
    validate_unique(tree, &mut BTreeSet::new(), &mut BTreeSet::new(), 0, &mut 0)?;
    let removed = match input.get("removed") {
        Some(Value::Array(a)) => a.iter().map(nat).collect::<Result<BTreeSet<_>, _>>()?,
        None if with_limits => BTreeSet::new(),
        _ => return Err(AdapterError::Decode("missing removed".into())),
    };
    let mut doc = Document::with_version("1.7");
    let catalog = doc.new_object_id();
    let root = doc.new_object_id();
    let structure = doc.new_object_id();
    let sentinel = doc.new_object_id();
    doc.objects.insert(sentinel, Object::Dictionary(dictionary! {"Type" => "Page", "Parent" => root, "MediaBox" => vec![0.into(),0.into(),100.into(),100.into()]}));
    let mut pages = vec![sentinel];
    let mut elements = Vec::new();
    let mut deletion = Vec::new();
    let parent_tree = build(
        tree,
        &mut doc,
        root,
        structure,
        &removed,
        &mut pages,
        &mut elements,
        &mut deletion,
        0,
        &mut 0,
    )?;
    if deletion.is_empty() {
        let extra = doc.new_object_id();
        doc.objects.insert(extra, Object::Dictionary(dictionary! {"Type" => "Page", "Parent" => root, "MediaBox" => vec![0.into(),0.into(),100.into(),100.into()]}));
        pages.push(extra);
        deletion.push(u32::try_from(pages.len()).map_err(|e| AdapterError::Decode(e.to_string()))?);
    }
    doc.objects.insert(root, Object::Dictionary(dictionary! {"Type" => "Pages", "Count" => i64::try_from(pages.len()).map_err(|e| AdapterError::Decode(e.to_string()))?, "Kids" => pages.into_iter().map(Object::Reference).collect::<Vec<_>>() }));
    doc.objects.insert(
        structure,
        Object::Dictionary(
            dictionary! {"Type" => "StructTreeRoot", "K" => elements, "ParentTree" => parent_tree},
        ),
    );
    doc.objects.insert(
        catalog,
        Object::Dictionary(
            dictionary! {"Type" => "Catalog", "Pages" => root, "StructTreeRoot" => structure},
        ),
    );
    doc.trailer = dictionary! {"Root" => catalog};
    let mut bytes = Vec::new();
    doc.save_to(&mut bytes)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let limits = Limits::default();
    let loaded = load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let output = noko_plugin_pdf_write::delete_pages_with_warnings(loaded, &deletion, &limits)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let output = load_document(&output.output, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let catalog = output
        .doc
        .trailer
        .get(b"Root")
        .and_then(Object::as_reference)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let structure = output
        .doc
        .get_dictionary(catalog)
        .and_then(|d| d.get(b"StructTreeRoot"))
        .and_then(Object::as_reference)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let preserve_empty_root = tree
        .get("pairs")
        .and_then(Value::as_array)
        .is_some_and(Vec::is_empty)
        || tree
            .get("children")
            .and_then(Value::as_array)
            .is_some_and(Vec::is_empty);
    let tree = output
        .doc
        .get_dictionary(structure)
        .and_then(|d| d.get(b"ParentTree"))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    project(tree, &output.doc, with_limits, 0, preserve_empty_root)
}
pub(super) fn prune(input: &Value) -> Result<Value, AdapterError> {
    run(input, false)
}
pub(super) fn limits(input: &Value) -> Result<Value, AdapterError> {
    run(input, true)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parent_tree_prunes_and_recomputes_limits_through_page_deletion() {
        let tree = json!({"kind":"branch","children":[{"kind":"leaf","pairs":[["1","1"],["2","2"],["3","3"]]}]});
        assert_eq!(
            prune(&json!({"tree":tree,"removed":["1","3"]})).unwrap(),
            json!({"kind":"branch","children":[{"kind":"leaf","pairs":[["2","2"]]}]})
        );
        assert_eq!(
            limits(&json!({"tree":tree})).unwrap(),
            json!({"kind":"branch","limits":null,"children":[{"kind":"leaf","limits":["1","3"],"pairs":[["1","1"],["2","2"],["3","3"]]}]})
        );
    }

    #[test]
    fn projection_preserves_empty_nodes_and_rejects_duplicate_identity() {
        let doc = Document::with_version("1.7");
        let empty_leaf = Object::Dictionary(dictionary! {"Nums" => Vec::<Object>::new()});
        assert_eq!(
            project(&empty_leaf, &doc, false, 0, false).unwrap(),
            Value::Null
        );
        assert_eq!(
            project(&empty_leaf, &doc, false, 0, true).unwrap(),
            json!({"kind":"leaf","pairs":[]})
        );
        assert_eq!(
            project(&empty_leaf, &doc, true, 0, false).unwrap(),
            json!({"kind":"leaf","limits":null,"pairs":[]})
        );
        let empty_branch = Object::Dictionary(dictionary! {"Kids" => vec![empty_leaf]});
        assert_eq!(
            project(&empty_branch, &doc, false, 0, false).unwrap(),
            json!({"kind":"branch","children":[{"kind":"leaf","pairs":[]}]})
        );
        let empty_root = Object::Dictionary(dictionary! {"Kids" => Vec::<Object>::new()});
        assert_eq!(
            project(&empty_root, &doc, false, 0, false).unwrap(),
            Value::Null
        );
        let tree = json!({"kind":"branch","children":[{"kind":"leaf","pairs":[["1","1"]]},{"kind":"leaf","pairs":[["2","2"]]}]});
        assert_eq!(
            prune(&json!({"tree":tree,"removed":["1","2"]})).unwrap(),
            Value::Null
        );
        for tree in [
            json!({"kind":"leaf","pairs":[["1","7"],["1","8"]]}),
            json!({"kind":"branch","children":[{"kind":"leaf","pairs":[["1","7"]]},{"kind":"leaf","pairs":[["2","7"]]}]}),
        ] {
            assert!(
                validate_unique(&tree, &mut BTreeSet::new(), &mut BTreeSet::new(), 0, &mut 0)
                    .is_err()
            );
        }
    }
}
