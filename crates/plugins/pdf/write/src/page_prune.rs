use lopdf::{Document, Object, ObjectId};
use noko_plugin_pdf_core::{ErrorKind, PdfError};
use std::collections::{HashMap, HashSet};

// Remove only link targets which lead to discarded pages. Page objects retain their
// object IDs when the tree is flattened, so surviving destinations need no rewrite.
pub(crate) fn prune(
    doc: &mut Document,
    root: ObjectId,
    removed: &HashSet<ObjectId>,
) -> Result<Vec<String>, PdfError> {
    if !removed.is_empty() {
        let form = doc
            .get_dictionary(root)
            .ok()
            .and_then(|catalog| catalog.get(b"AcroForm").ok())
            .cloned();
        if let Some(form) = form {
            let mut current = form;
            let mut seen = HashSet::new();
            while let Object::Reference(id) = current {
                if !seen.insert(id) {
                    break;
                }
                let Some(next) = doc.objects.get(&id).cloned() else {
                    break;
                };
                if let Object::Dictionary(_) = next {
                    if let Ok(dict) = doc.get_dictionary_mut(id) {
                        dict.remove(b"XFA");
                    }
                    break;
                }
                current = next;
            }
            if let Ok(catalog) = doc.get_dictionary_mut(root) {
                if let Ok(Object::Dictionary(form)) = catalog.get_mut(b"AcroForm") {
                    form.remove(b"XFA");
                }
                catalog.remove(b"NeedsRendering");
            }
        }
    }
    let mut removed_widgets = HashSet::new();
    let mut removed_files = HashSet::new();
    let mut kept_files = HashSet::new();
    for page in doc.get_pages().into_values().chain(removed.iter().copied()) {
        let mut files = HashSet::new();
        if let Ok(dict) = doc.get_dictionary(page) {
            if let Ok(af) = dict.get(b"AF") {
                if removed.contains(&page) && has_direct_file(doc, af)? {
                    return Err(unsupported());
                }
                collect_file_refs(doc, af, &mut files)?;
            }
            if let Ok(annots) = dict.get(b"Annots")
                && let Some(Object::Array(items)) = resolve(doc, annots)
            {
                for item in items {
                    if let Some(Object::Dictionary(annotation)) = resolve(doc, item)
                        && annotation.get(b"Subtype").and_then(Object::as_name).ok()
                            == Some(b"FileAttachment")
                        && let Ok(file) = annotation.get(b"FS")
                    {
                        if removed.contains(&page) && has_direct_file(doc, file)? {
                            return Err(unsupported());
                        }
                        collect_file_refs(doc, file, &mut files)?;
                    }
                }
            }
        }
        if removed.contains(&page) {
            removed_files.extend(files);
        } else {
            kept_files.extend(files);
        }
    }
    removed_files.retain(|id| !kept_files.contains(id));
    for id in removed {
        if let Ok(page) = doc.get_dictionary(*id)
            && let Ok(annots) = page.get(b"Annots")
        {
            let annots = resolve(doc, annots);
            if let Some(Object::Array(items)) = annots {
                for item in items {
                    if let Ok(id) = item.as_reference() {
                        removed_widgets.insert(id);
                    } else if item
                        .as_dict()
                        .ok()
                        .and_then(|d| d.get(b"Subtype").ok())
                        .and_then(|v| v.as_name().ok())
                        == Some(b"Widget")
                    {
                        return Err(unsupported());
                    }
                }
            }
        }
    }
    for (&id, object) in &doc.objects {
        if let Ok(dict) = object.as_dict()
            && dict
                .get(b"P")
                .and_then(Object::as_reference)
                .ok()
                .is_some_and(|page| removed.contains(&page))
            && (dict.has(b"FT")
                || dict.get(b"Subtype").and_then(Object::as_name).ok() == Some(b"Widget"))
        {
            removed_widgets.insert(id);
        }
    }
    // A field hierarchy may own values above its widget annotations. Remove a
    // parent only when all of its children are removed, preserving shared fields.
    loop {
        let mut added = Vec::new();
        for (&id, object) in &doc.objects {
            if removed_widgets.contains(&id) {
                continue;
            }
            let Ok(dict) = object.as_dict() else {
                continue;
            };
            let Ok(kids) = dict.get(b"Kids") else {
                continue;
            };
            let Some(Object::Array(kids)) = resolve(doc, kids) else {
                continue;
            };
            if !kids.is_empty()
                && kids.iter().all(|kid| {
                    kid.as_reference()
                        .ok()
                        .is_some_and(|id| removed_widgets.contains(&id))
                })
            {
                added.push(id);
            }
        }
        if added.is_empty() {
            break;
        }
        removed_widgets.extend(added);
    }
    removed_widgets.extend(removed_files);
    let mut removed_names = HashSet::new();
    let mut names = HashMap::new();
    if let Ok(catalog) = doc.get_dictionary(root) {
        if let Ok(tree) = catalog.get(b"Names")
            && let Some(Object::Dictionary(tree)) = resolve(doc, tree)
            && let Ok(dests) = tree.get(b"Dests")
        {
            collect_names(dests, doc, removed, &mut names, &mut HashSet::new());
        }
        if let Ok(dests) = catalog.get(b"Dests")
            && let Some(Object::Dictionary(dests)) = resolve(doc, dests)
        {
            for (name, target) in dests.iter() {
                names.insert(
                    name.clone(),
                    target_removed(target, doc, removed, &HashSet::new()),
                );
            }
        }
    }
    for (name, is_removed) in names {
        if is_removed {
            removed_names.insert(name);
        }
    }
    let mut warnings = Vec::new();
    if !crate::structure_prune::prune(doc, root, removed) {
        if let Ok(catalog) = doc.get_dictionary_mut(root) {
            catalog.remove(b"StructTreeRoot");
            catalog.remove(b"MarkInfo");
        }
        warnings.push("Structure tree removed because it could not be safely pruned".to_string());
    }
    let snapshot = doc.clone();
    prune_outlines(doc, &snapshot, root, removed, &removed_names, &mut warnings);
    let legacy_dests = snapshot
        .get_dictionary(root)
        .ok()
        .and_then(|catalog| catalog.get(b"Dests").ok())
        .cloned();
    if let Some(Object::Reference(id)) = legacy_dests
        && let Ok(dests) = doc.get_dictionary_mut(id)
    {
        for name in &removed_names {
            dests.remove(name);
        }
    }
    if let Ok(catalog) = doc.get_dictionary_mut(root)
        && let Ok(Object::Dictionary(dests)) = catalog.get_mut(b"Dests")
    {
        for name in &removed_names {
            dests.remove(name);
        }
    }
    let name_arrays: HashSet<_> = snapshot
        .objects
        .values()
        .filter_map(|object| {
            object
                .as_dict()
                .ok()?
                .get(b"Names")
                .ok()?
                .as_reference()
                .ok()
        })
        .collect();
    for id in name_arrays {
        if let Some(Object::Array(items)) = doc.objects.get_mut(&id) {
            prune_name_pairs(items, &snapshot, removed, &removed_widgets, &removed_names);
        }
    }
    for object in doc.objects.values_mut() {
        clean(object, &snapshot, removed, &removed_widgets, &removed_names);
    }
    recompute_name_tree_limits(doc, root);
    Ok(warnings)
}

fn recompute_name_tree_limits(doc: &mut Document, root: ObjectId) {
    let Some(mut names) = doc
        .get_dictionary(root)
        .ok()
        .and_then(|catalog| catalog.get(b"Names").ok())
        .cloned()
    else {
        return;
    };
    recompute_catalog_names(&mut names, doc, &mut HashSet::new());
    if let Ok(catalog) = doc.get_dictionary_mut(root) {
        catalog.set("Names", names);
    }
}

fn recompute_catalog_names(object: &mut Object, doc: &mut Document, seen: &mut HashSet<ObjectId>) {
    if let Object::Reference(id) = object {
        let id = *id;
        if !seen.insert(id) || seen.len() >= 128 {
            return;
        }
        if let Some(mut value) = doc.objects.get(&id).cloned() {
            recompute_catalog_names(&mut value, doc, seen);
            doc.objects.insert(id, value);
        }
    } else if let Object::Dictionary(names) = object {
        for (_, tree) in names.iter_mut() {
            name_limits(tree, doc, &mut HashSet::new(), 0);
        }
    }
}

fn name_limits(
    object: &mut Object,
    doc: &mut Document,
    seen: &mut HashSet<ObjectId>,
    depth: usize,
) -> Option<(Object, Object)> {
    if depth >= 128 {
        return None;
    }
    if let Object::Reference(id) = object {
        let id = *id;
        if !seen.insert(id) {
            return None;
        }
        let mut value = doc.objects.get(&id)?.clone();
        let result = name_limits(&mut value, doc, seen, depth);
        doc.objects.insert(id, value);
        return result;
    }
    let Object::Dictionary(dict) = object else {
        return None;
    };
    let mut bounds = Vec::new();
    if let Ok(names) = dict.get(b"Names")
        && let Some(Object::Array(items)) = resolve(doc, names)
    {
        for pair in items.as_chunks::<2>().0 {
            if matches!(pair[0], Object::String(_, _)) {
                bounds.push(pair[0].clone());
            }
        }
    }
    if let Ok(kids) = dict.get_mut(b"Kids") {
        let mut value = kids.clone();
        if let Object::Reference(id) = value {
            if let Some(Object::Array(mut items)) = doc.objects.get(&id).cloned() {
                items.retain_mut(|item| {
                    if let Some((a, b)) = name_limits(item, doc, seen, depth + 1) {
                        bounds.extend([a, b]);
                        true
                    } else {
                        false
                    }
                });
                doc.objects.insert(id, Object::Array(items));
            }
        } else if let Object::Array(items) = &mut value {
            items.retain_mut(|item| {
                if let Some((a, b)) = name_limits(item, doc, seen, depth + 1) {
                    bounds.extend([a, b]);
                    true
                } else {
                    false
                }
            });
            *kids = value;
        }
    }
    bounds.sort_by(|a, b| match (a, b) {
        (Object::String(a, _), Object::String(b, _)) => a.cmp(b),
        _ => std::cmp::Ordering::Equal,
    });
    if let (Some(first), Some(last)) = (bounds.first(), bounds.last()) {
        let result = (first.clone(), last.clone());
        if depth == 0 {
            dict.remove(b"Limits");
        } else {
            dict.set("Limits", vec![result.0.clone(), result.1.clone()]);
        }
        Some(result)
    } else {
        dict.remove(b"Limits");
        None
    }
}

fn unsupported() -> PdfError {
    PdfError::new(
        ErrorKind::Unsupported,
        "page-associated data has unsupported ownership",
    )
}

fn file_objects<'a>(doc: &'a Document, object: &'a Object) -> Result<Vec<&'a Object>, PdfError> {
    let mut pending = vec![(object, 0)];
    let mut seen = HashSet::new();
    let mut leaves = Vec::new();
    while let Some((object, depth)) = pending.pop() {
        if depth >= 128 {
            return Err(unsupported());
        }
        match object {
            Object::Reference(id) if matches!(doc.objects.get(id), Some(Object::Array(_))) => {
                if !seen.insert(*id) {
                    return Err(unsupported());
                }
                pending.push((&doc.objects[id], depth + 1));
            }
            Object::Array(items) => {
                pending.extend(items.iter().map(|item| (item, depth + 1)));
            }
            _ => leaves.push(object),
        }
    }
    Ok(leaves)
}

fn has_direct_file(doc: &Document, object: &Object) -> Result<bool, PdfError> {
    Ok(file_objects(doc, object)?
        .iter()
        .any(|item| !matches!(item, Object::Reference(_))))
}

fn collect_file_refs(
    doc: &Document,
    object: &Object,
    files: &mut HashSet<ObjectId>,
) -> Result<(), PdfError> {
    for item in file_objects(doc, object)? {
        if let Object::Reference(id) = item {
            files.insert(*id);
        }
    }
    Ok(())
}
fn resolve<'a>(doc: &'a Document, mut obj: &'a Object) -> Option<&'a Object> {
    let mut seen = HashSet::new();
    while let Object::Reference(id) = obj {
        if !seen.insert(*id) {
            return None;
        }
        obj = doc.objects.get(id)?;
    }
    Some(obj)
}
fn target_removed(
    obj: &Object,
    doc: &Document,
    removed: &HashSet<ObjectId>,
    names: &HashSet<Vec<u8>>,
) -> bool {
    let mut current = obj;
    let mut seen = HashSet::new();
    for _ in 0..128 {
        match current {
            Object::Name(name) | Object::String(name, _) => return names.contains(name),
            Object::Array(items) => {
                return items
                    .first()
                    .and_then(|v| v.as_reference().ok())
                    .is_some_and(|id| removed.contains(&id));
            }
            Object::Reference(id) => {
                if removed.contains(id) || !seen.insert(*id) {
                    return true;
                }
                let Some(next) = doc.objects.get(id) else {
                    return false;
                };
                current = next;
            }
            Object::Dictionary(d) => {
                let Ok(next) = d.get(b"D") else {
                    return false;
                };
                current = next;
            }
            _ => return false,
        }
    }
    true
}
fn collect_names(
    object: &Object,
    doc: &Document,
    removed: &HashSet<ObjectId>,
    names: &mut HashMap<Vec<u8>, bool>,
    seen: &mut HashSet<ObjectId>,
) {
    if let Object::Reference(id) = object {
        if !seen.insert(*id) {
            return;
        }
        if let Some(object) = doc.objects.get(id) {
            collect_names(object, doc, removed, names, seen);
        }
        return;
    }
    if let Object::Dictionary(dict) = object {
        if let Ok(items) = dict.get(b"Names")
            && let Some(Object::Array(items)) = resolve(doc, items)
        {
            for pair in items.chunks(2) {
                if pair.len() != 2 {
                    continue;
                }
                if let Object::String(name, _) | Object::Name(name) = &pair[0] {
                    names.insert(
                        name.clone(),
                        target_removed(&pair[1], doc, removed, &HashSet::new()),
                    );
                }
            }
        }
        if let Ok(kids) = dict.get(b"Kids")
            && let Some(Object::Array(kids)) = resolve(doc, kids)
        {
            for kid in kids {
                collect_names(kid, doc, removed, names, seen);
            }
        }
    }
}
fn clean(
    object: &mut Object,
    doc: &Document,
    removed: &HashSet<ObjectId>,
    widgets: &HashSet<ObjectId>,
    names: &HashSet<Vec<u8>>,
) {
    match object {
        Object::Dictionary(d) => {
            if d.get(b"Dest")
                .ok()
                .is_some_and(|v| target_removed(v, doc, removed, names))
            {
                d.remove(b"Dest");
            }
            if d.get(b"OpenAction")
                .ok()
                .is_some_and(|v| target_removed(v, doc, removed, names))
            {
                d.remove(b"OpenAction");
            }
            if d.get(b"A")
                .ok()
                .and_then(|v| resolve(doc, v))
                .and_then(|v| v.as_dict().ok())
                .is_some_and(|a| {
                    a.get(b"S").and_then(Object::as_name).ok() == Some(b"GoTo")
                        && a.get(b"D")
                            .ok()
                            .is_some_and(|v| target_removed(v, doc, removed, names))
                })
            {
                d.remove(b"A");
            }
            if let Ok(Object::Array(items)) = d.get_mut(b"Names") {
                prune_name_pairs(items, doc, removed, widgets, names);
            }
            for key in [b"Fields".as_slice(), b"Kids"] {
                if let Ok(Object::Array(items)) = d.get_mut(key) {
                    items.retain(|item| !direct_field_removed(item, doc, removed, widgets, 0));
                }
            }
            for (_, value) in d.iter_mut() {
                clean(value, doc, removed, widgets, names);
            }
        }
        Object::Array(items) => {
            items.retain(|v| {
                !v.as_reference()
                    .ok()
                    .is_some_and(|id| widgets.contains(&id))
            });
            for item in items {
                clean(item, doc, removed, widgets, names);
            }
        }
        Object::Stream(s) => {
            for (_, value) in s.dict.iter_mut() {
                clean(value, doc, removed, widgets, names);
            }
        }
        _ => {}
    }
}

fn direct_field_removed(
    object: &Object,
    doc: &Document,
    removed: &HashSet<ObjectId>,
    widgets: &HashSet<ObjectId>,
    depth: usize,
) -> bool {
    if depth >= 128 {
        return false;
    }
    if let Object::Reference(id) = object {
        return widgets.contains(id);
    }
    let Object::Dictionary(dict) = object else {
        return false;
    };
    if dict
        .get(b"P")
        .and_then(Object::as_reference)
        .ok()
        .is_some_and(|id| removed.contains(&id))
    {
        return true;
    }
    if let Ok(kids) = dict.get(b"Kids")
        && let Some(Object::Array(kids)) = resolve(doc, kids)
    {
        return !kids.is_empty()
            && kids
                .iter()
                .all(|kid| direct_field_removed(kid, doc, removed, widgets, depth + 1));
    }
    false
}

fn prune_outlines(
    doc: &mut Document,
    snapshot: &Document,
    root: ObjectId,
    removed: &HashSet<ObjectId>,
    names: &HashSet<Vec<u8>>,
    warnings: &mut Vec<String>,
) {
    let outline = snapshot
        .get_dictionary(root)
        .ok()
        .and_then(|d| d.get(b"Outlines").ok())
        .cloned();
    let Some(outline) = outline else {
        return;
    };
    let id = match outline {
        Object::Reference(id) if snapshot.get_dictionary(id).is_ok() => id,
        Object::Dictionary(ref dict) => {
            warnings.push("Direct outline dictionary was repaired".to_string());
            doc.add_object(dict.clone())
        }
        _ => {
            if let Ok(catalog) = doc.get_dictionary_mut(root) {
                catalog.remove(b"Outlines");
            }
            warnings.push("Malformed outline was removed".to_string());
            return;
        }
    };
    if !matches!(outline, Object::Reference(_))
        && let Ok(catalog) = doc.get_dictionary_mut(root)
    {
        catalog.set("Outlines", id);
    }
    let mut source = snapshot.clone();
    if let std::collections::btree_map::Entry::Vacant(entry) = source.objects.entry(id)
        && let Some(value) = doc.objects.get(&id)
    {
        entry.insert(value.clone());
    }
    let mut visited = HashSet::new();
    outline_children(doc, &source, id, removed, names, &mut visited, warnings, 0);
}

#[allow(clippy::too_many_arguments)]
fn outline_children(
    doc: &mut Document,
    snapshot: &Document,
    parent: ObjectId,
    removed: &HashSet<ObjectId>,
    names: &HashSet<Vec<u8>>,
    visited: &mut HashSet<ObjectId>,
    warnings: &mut Vec<String>,
    depth: usize,
) -> Vec<ObjectId> {
    if depth >= 128 {
        warnings.push("Malformed outline branch was removed".into());
        return Vec::new();
    }
    let Ok(original) = snapshot.get_dictionary(parent) else {
        return Vec::new();
    };
    let mut current = outline_link(original, b"First", warnings);
    if current.is_none() && original.has(b"Last") && !original.has(b"First") {
        warnings.push("Malformed outline branch was removed".into());
    }
    let mut kept = Vec::new();
    while let Some(id) = current {
        if !visited.insert(id) {
            warnings.push("Cyclic outline branch was removed".into());
            break;
        }
        let Ok(item) = snapshot.get_dictionary(id) else {
            warnings.push("Malformed outline branch was removed".into());
            break;
        };
        current = outline_link(item, b"Next", warnings);
        let drop = item
            .get(b"Dest")
            .ok()
            .is_some_and(|v| target_removed(v, snapshot, removed, names))
            || item
                .get(b"A")
                .ok()
                .and_then(|v| resolve(snapshot, v))
                .and_then(|v| v.as_dict().ok())
                .is_some_and(|a| {
                    a.get(b"S").and_then(Object::as_name).ok() == Some(b"GoTo")
                        && a.get(b"D")
                            .ok()
                            .is_some_and(|v| target_removed(v, snapshot, removed, names))
                });
        let children = outline_children(
            doc,
            snapshot,
            id,
            removed,
            names,
            visited,
            warnings,
            depth + 1,
        );
        if drop {
            kept.extend(children);
            doc.objects.remove(&id);
        } else {
            kept.push(id);
        }
    }
    let mut visible = 0i64;
    for (index, id) in kept.iter().enumerate() {
        if let Ok(item) = doc.get_dictionary_mut(*id) {
            item.set("Parent", parent);
            if index > 0 {
                item.set("Prev", kept[index - 1]);
            } else {
                item.remove(b"Prev");
            }
            if let Some(next) = kept.get(index + 1) {
                item.set("Next", *next);
            } else {
                item.remove(b"Next");
            }
            visible += 1 + item
                .get(b"Count")
                .and_then(Object::as_i64)
                .unwrap_or(0)
                .max(0);
        }
    }
    if let Ok(dict) = doc.get_dictionary_mut(parent) {
        if let (Some(first), Some(last)) = (kept.first(), kept.last()) {
            dict.set("First", *first);
            dict.set("Last", *last);
            let closed = original.get(b"Count").and_then(Object::as_i64).unwrap_or(0) < 0;
            dict.set("Count", if closed { -visible } else { visible });
        } else {
            dict.remove(b"First");
            dict.remove(b"Last");
            dict.remove(b"Count");
        }
    }
    kept
}

fn outline_link(
    dict: &lopdf::Dictionary,
    key: &[u8],
    warnings: &mut Vec<String>,
) -> Option<ObjectId> {
    match dict.get(key) {
        Ok(Object::Reference(id)) => Some(*id),
        Ok(_) => {
            warnings.push("Malformed outline branch was removed".into());
            None
        }
        Err(_) => None,
    }
}

fn prune_name_pairs(
    items: &mut Vec<Object>,
    doc: &Document,
    removed: &HashSet<ObjectId>,
    excluded: &HashSet<ObjectId>,
    names: &HashSet<Vec<u8>>,
) {
    let mut i = 0;
    while i + 1 < items.len() {
        if target_removed(&items[i + 1], doc, removed, names)
            || target_removed(&items[i + 1], doc, excluded, &HashSet::new())
        {
            items.drain(i..i + 2);
        } else {
            i += 2;
        }
    }
}
