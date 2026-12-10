use lopdf::{Document, Object, ObjectId};
use std::collections::HashSet;

// Remove aliases throughout the document, not just the tree: outline /SE and
// other references can otherwise keep discarded structure and page content alive.
pub(crate) fn prune(doc: &mut Document, root: ObjectId, removed: &HashSet<ObjectId>) -> bool {
    let mut old_tree_ids = HashSet::new();
    if let Some(tree) = doc
        .get_dictionary(root)
        .ok()
        .and_then(|d| d.get(b"StructTreeRoot").ok())
    {
        collect_tree_ids(tree, doc, &mut old_tree_ids);
    }
    let mut discarded = HashSet::new();
    let mut visited = HashSet::new();
    let success = prune_inner(doc, root, removed, &mut discarded, &mut visited);
    let retained: HashSet<_> = visited.difference(&discarded).copied().collect();
    let mut forbidden = if success { discarded } else { old_tree_ids };
    // Elements outside /K are not part of the surviving tree, even if an
    // outline or annotation is their only remaining owner.
    for (id, object) in &doc.objects {
        if let Object::Dictionary(dict) = object
            && dict.get(b"Type").and_then(Object::as_name).ok() == Some(b"StructElem")
            && (!success
                || !visited.contains(id)
                || dict
                    .get(b"Pg")
                    .ok()
                    .and_then(|p| p.as_reference().ok())
                    .is_some_and(|p| removed.contains(&p)))
        {
            forbidden.insert(*id);
        }
    }
    // A malformed /K may point out of the structure tree. Never erase page
    // infrastructure, annotations, or objects belonging to page resources.
    let mut protected = HashSet::new();
    for (id, object) in &doc.objects {
        if let Object::Dictionary(dict) = object {
            let typ = dict.get(b"Type").and_then(Object::as_name).unwrap_or(b"");
            if matches!(typ, b"Page" | b"Pages" | b"Annot" | b"Catalog") {
                protected.insert(*id);
            }
            if (typ == b"Pages" || typ == b"Page" && !removed.contains(id))
                && let Ok(resources) = dict.get(b"Resources")
            {
                collect_resource_ids(resources, doc, &mut protected);
            }
            if typ == b"Page"
                && !removed.contains(id)
                && let Ok(annots) = dict.get(b"Annots")
            {
                if let Object::Reference(id) = annots {
                    protected.insert(*id);
                }
                if let Some(Object::Array(items)) = resolve(doc, annots) {
                    protected.extend(items.iter().filter_map(|item| item.as_reference().ok()));
                }
            }
            if typ == b"Page" && !removed.contains(id) {
                for key in [b"Contents".as_slice(), b"Thumb", b"Metadata"] {
                    if let Ok(value) = dict.get(key) {
                        collect_resource_ids(value, doc, &mut protected);
                    }
                }
            }
        }
    }
    // Preserve objects reachable through independent, non-structure owners.  Do
    // not follow back-pointers or /SE: those can lead back into the discarded
    // structure tree and, in turn, to removed pages.
    if let Ok(catalog) = doc.get_dictionary(root) {
        for key in [b"Outlines".as_slice(), b"AcroForm", b"Names"] {
            if let Ok(value) = catalog.get(key) {
                collect_protected_ids(value, doc, removed, &mut protected);
            }
        }
    }
    for (id, object) in &doc.objects {
        if !removed.contains(id)
            && let Object::Dictionary(dict) = object
            && dict.get(b"Type").and_then(Object::as_name).ok() == Some(b"Page")
        {
            collect_protected_ids(object, doc, removed, &mut protected);
        }
    }
    forbidden.retain(|id| {
        !protected.contains(id)
            || doc.get_dictionary(*id).ok().is_some_and(|dict| {
                dict.get(b"Type").and_then(Object::as_name).ok() == Some(b"StructElem")
            })
    });
    for object in doc.objects.values_mut() {
        remove_references(object, &forbidden);
        prune_external_structure_refs(object, success.then_some(&retained));
    }
    if !success {
        for object in doc.objects.values_mut() {
            clear_structure_keys(object);
        }
    }
    success
}

// /SE has a structure-element role even when its target omits /Type.
fn prune_external_structure_refs(object: &mut Object, retained: Option<&HashSet<ObjectId>>) {
    match object {
        Object::Dictionary(dict) => {
            if dict.get(b"SE").ok().is_some_and(|value| {
                !value
                    .as_reference()
                    .ok()
                    .is_some_and(|id| retained.is_some_and(|retained| retained.contains(&id)))
            }) {
                dict.remove(b"SE");
            }
            for (_, value) in dict.iter_mut() {
                prune_external_structure_refs(value, retained);
            }
        }
        Object::Array(items) => {
            for item in items {
                prune_external_structure_refs(item, retained);
            }
        }
        Object::Stream(stream) => {
            let mut dict = Object::Dictionary(std::mem::take(&mut stream.dict));
            prune_external_structure_refs(&mut dict, retained);
            if let Object::Dictionary(value) = dict {
                stream.dict = value;
            }
        }
        _ => {}
    }
}

fn collect_resource_ids(value: &Object, doc: &Document, ids: &mut HashSet<ObjectId>) {
    let mut pending = vec![value];
    while let Some(value) = pending.pop() {
        match value {
            Object::Reference(id) if ids.insert(*id) => {
                if let Some(object) = doc.objects.get(id) {
                    pending.push(object);
                }
            }
            Object::Array(items) => pending.extend(items),
            Object::Dictionary(dict) => pending.extend(dict.iter().map(|(_, value)| value)),
            Object::Stream(stream) => pending.extend(stream.dict.iter().map(|(_, value)| value)),
            _ => {}
        }
    }
}

// Follow ordinary ownership edges without following structure aliases or page
// back-pointers, which could otherwise protect removed content.
fn collect_protected_ids(
    value: &Object,
    doc: &Document,
    removed: &HashSet<ObjectId>,
    ids: &mut HashSet<ObjectId>,
) {
    let mut pending = vec![value];
    let mut seen = HashSet::new();
    while let Some(value) = pending.pop() {
        match value {
            Object::Reference(id) if !removed.contains(id) && seen.insert(*id) => {
                ids.insert(*id);
                if let Some(object) = doc.objects.get(id) {
                    pending.push(object);
                }
            }
            Object::Array(items) => pending.extend(items),
            Object::Dictionary(dict) => pending.extend(dict.iter().filter_map(|(key, value)| {
                (!matches!(
                    key.as_slice(),
                    b"Parent" | b"P" | b"Pg" | b"SE" | b"StructTreeRoot" | b"ParentTree"
                ))
                .then_some(value)
            })),
            Object::Stream(stream) => {
                pending.extend(stream.dict.iter().filter_map(|(key, value)| {
                    (!matches!(
                        key.as_slice(),
                        b"Parent" | b"P" | b"Pg" | b"SE" | b"StructTreeRoot" | b"ParentTree"
                    ))
                    .then_some(value)
                }))
            }
            _ => {}
        }
    }
}

// Follow structure and parent-tree edges only; page and parent links leave the tree.
fn collect_tree_ids(tree: &Object, doc: &Document, ids: &mut HashSet<ObjectId>) {
    let mut pending = vec![tree];
    while let Some(value) = pending.pop() {
        match value {
            Object::Reference(id) if ids.insert(*id) => {
                if let Some(object) = doc.objects.get(id) {
                    pending.push(object);
                }
            }
            Object::Array(items) => pending.extend(items),
            Object::Dictionary(dict) => {
                for key in [
                    b"K".as_slice(),
                    b"ParentTree",
                    b"IDTree",
                    b"Kids",
                    b"Nums",
                    b"Names",
                    b"Ref",
                ] {
                    if let Ok(value) = dict.get(key) {
                        pending.push(value);
                    }
                }
            }
            _ => {}
        }
    }
}

fn clear_structure_keys(object: &mut Object) {
    match object {
        Object::Dictionary(dict) => {
            dict.remove(b"StructParent");
            dict.remove(b"StructParents");
            for (_, value) in dict.iter_mut() {
                clear_structure_keys(value);
            }
        }
        Object::Array(items) => {
            for item in items {
                clear_structure_keys(item);
            }
        }
        Object::Stream(stream) => {
            stream.dict.remove(b"StructParent");
            stream.dict.remove(b"StructParents");
            for (_, value) in stream.dict.iter_mut() {
                clear_structure_keys(value);
            }
        }
        _ => {}
    }
}

fn remove_references(object: &mut Object, forbidden: &HashSet<ObjectId>) {
    match object {
        Object::Reference(id) if forbidden.contains(id) => *object = Object::Null,
        Object::Array(items) => {
            for item in items {
                remove_references(item, forbidden);
            }
        }
        Object::Dictionary(dict) => {
            let keys: Vec<_> = dict
                .iter()
                .filter(
                    |(_, value)| matches!(value, Object::Reference(id) if forbidden.contains(id)),
                )
                .map(|(key, _)| key.clone())
                .collect();
            for key in keys {
                dict.remove(&key);
            }
            for (_, value) in dict.iter_mut() {
                remove_references(value, forbidden);
            }
        }
        Object::Stream(stream) => {
            let keys: Vec<_> = stream
                .dict
                .iter()
                .filter(
                    |(_, value)| matches!(value, Object::Reference(id) if forbidden.contains(id)),
                )
                .map(|(key, _)| key.clone())
                .collect();
            for key in keys {
                stream.dict.remove(&key);
            }
            for (_, value) in stream.dict.iter_mut() {
                remove_references(value, forbidden);
            }
        }
        _ => {}
    }
}

// Work on a clone: a malformed or ambiguous structure must never survive partially.
fn prune_inner(
    doc: &mut Document,
    root: ObjectId,
    removed: &HashSet<ObjectId>,
    discarded: &mut HashSet<ObjectId>,
    visited: &mut HashSet<ObjectId>,
) -> bool {
    let Some(tree) = doc
        .get_dictionary(root)
        .ok()
        .and_then(|d| d.get(b"StructTreeRoot").ok())
        .cloned()
    else {
        return true;
    };
    let mut copy = doc.clone();
    let mut removed_keys = HashSet::new();
    let mut removed_annotations = HashSet::new();
    for id in removed {
        let Ok(page) = copy.get_dictionary(*id) else {
            return false;
        };
        if let Ok(value) = page.get(b"StructParents") {
            let Ok(key) = value.as_i64() else {
                return false;
            };
            removed_keys.insert(key);
        }
        if let Ok(annots) = page.get(b"Annots") {
            let Some(Object::Array(items)) = resolve(&copy, annots) else {
                return false;
            };
            for item in items {
                if let Object::Reference(id) = item {
                    removed_annotations.insert(*id);
                }
                let Some(Object::Dictionary(annotation)) = resolve(&copy, item) else {
                    return false;
                };
                if let Ok(value) = annotation.get(b"StructParent") {
                    let Ok(key) = value.as_i64() else {
                        return false;
                    };
                    removed_keys.insert(key);
                }
            }
        }
    }
    let mut tree = tree;
    if prune_node(
        &mut tree,
        &mut copy,
        (removed, &removed_annotations),
        None,
        visited,
        discarded,
        0,
    )
    .is_err()
    {
        return false;
    }
    if prune_refs(&mut tree, &mut copy, visited, discarded).is_err() {
        return false;
    }
    let Some(Object::Dictionary(tree_dict)) = resolve(&copy, &tree).cloned() else {
        return false;
    };
    if let Ok(index) = tree_dict.get(b"IDTree") {
        let mut index = index.clone();
        if prune_id_tree(
            &mut index,
            &mut copy,
            discarded,
            visited,
            &mut HashSet::new(),
            0,
        )
        .is_err()
        {
            return false;
        }
        if !matches!(index, Object::Reference(_)) {
            if let Object::Reference(id) = tree {
                if let Ok(dict) = copy.get_dictionary_mut(id) {
                    dict.set("IDTree", index);
                }
            } else if let Object::Dictionary(ref mut dict) = tree {
                dict.set("IDTree", index);
            }
        }
    }
    if let Ok(parent_tree) = tree_dict.get(b"ParentTree") {
        let mut parent_tree = parent_tree.clone();
        if prune_parent_tree(
            &mut parent_tree,
            &mut copy,
            &removed_keys,
            discarded,
            visited,
            &mut HashSet::new(),
            0,
        )
        .is_err()
        {
            return false;
        }
        if number_limits(&mut parent_tree, &mut copy, &mut HashSet::new(), 0).is_err() {
            return false;
        }
        // Indirect parent trees were updated in place; direct trees need replacement.
        if !matches!(parent_tree, Object::Reference(_)) {
            if let Object::Reference(id) = tree {
                if let Ok(d) = copy.get_dictionary_mut(id) {
                    d.set("ParentTree", parent_tree);
                }
            } else if let Object::Dictionary(ref mut d) = tree {
                d.set("ParentTree", parent_tree);
            }
        }
    }
    if let Ok(catalog) = copy.get_dictionary_mut(root) {
        catalog.set("StructTreeRoot", tree);
    }
    *doc = copy;
    true
}

// /Ref contains structure-element references, which must not retain removed elements.
fn prune_refs(
    tree: &mut Object,
    doc: &mut Document,
    visited: &HashSet<ObjectId>,
    discarded: &HashSet<ObjectId>,
) -> Result<(), ()> {
    let snapshot = doc.clone();
    prune_inline_refs(tree, &snapshot, visited, discarded, 0)?;
    for id in visited {
        if !discarded.contains(id)
            && let Some(object) = doc.objects.get_mut(id)
        {
            prune_inline_refs(object, &snapshot, visited, discarded, 0)?;
        }
    }
    Ok(())
}

fn prune_inline_refs(
    object: &mut Object,
    doc: &Document,
    visited: &HashSet<ObjectId>,
    discarded: &HashSet<ObjectId>,
    depth: usize,
) -> Result<(), ()> {
    if depth >= 128 {
        return Err(());
    }
    match object {
        Object::Dictionary(dict) => {
            if let Ok(reference) = dict.get(b"Ref") {
                let Some(Object::Array(items)) = resolve(doc, reference) else {
                    return Err(());
                };
                let mut kept = Vec::new();
                for item in items {
                    let target = item.as_reference().map_err(|_| ())?;
                    if !visited.contains(&target) {
                        return Err(());
                    }
                    if !discarded.contains(&target) {
                        kept.push(item.clone());
                    }
                }
                if kept.is_empty() {
                    dict.remove(b"Ref");
                } else {
                    dict.set("Ref", kept);
                }
            }
            if let Ok(kids) = dict.get_mut(b"K") {
                prune_inline_refs(kids, doc, visited, discarded, depth + 1)?;
            }
        }
        Object::Array(items) => {
            for item in items {
                prune_inline_refs(item, doc, visited, discarded, depth + 1)?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn resolve<'a>(doc: &'a Document, mut value: &'a Object) -> Option<&'a Object> {
    let mut seen = HashSet::new();
    while let Object::Reference(id) = value {
        if !seen.insert(*id) {
            return None;
        }
        value = doc.objects.get(id)?;
    }
    Some(value)
}

fn prune_node(
    value: &mut Object,
    doc: &mut Document,
    removed_sets: (&HashSet<ObjectId>, &HashSet<ObjectId>),
    inherited: Option<ObjectId>,
    visited: &mut HashSet<ObjectId>,
    discarded: &mut HashSet<ObjectId>,
    depth: usize,
) -> Result<bool, ()> {
    if depth >= 128 {
        return Err(());
    }
    if let Object::Reference(id) = value {
        let id = *id;
        if !visited.insert(id) {
            return Err(());
        }
        let mut obj = doc.objects.get(&id).cloned().ok_or(())?;
        let keep = prune_node(
            &mut obj,
            doc,
            removed_sets,
            inherited,
            visited,
            discarded,
            depth + 1,
        )?;
        if keep {
            doc.objects.insert(id, obj);
        } else {
            discarded.insert(id);
        }
        return Ok(keep);
    }
    match value {
        Object::Integer(_) => inherited.map(|id| !removed_sets.0.contains(&id)).ok_or(()),
        Object::Array(items) => {
            let mut kept = Vec::new();
            for mut item in std::mem::take(items) {
                if prune_node(
                    &mut item,
                    doc,
                    removed_sets,
                    inherited,
                    visited,
                    discarded,
                    depth + 1,
                )? {
                    kept.push(item);
                }
            }
            *items = kept;
            Ok(!items.is_empty())
        }
        Object::Dictionary(dict) => {
            let page = match dict.get(b"Pg") {
                Ok(v) => Some(v.as_reference().map_err(|_| ())?),
                Err(_) => inherited,
            };
            let typ = dict.get(b"Type").and_then(Object::as_name).unwrap_or(b"");
            if typ == b"OBJR" {
                let page = page.ok_or(())?;
                if removed_sets.0.contains(&page) {
                    return Ok(false);
                }
                let obj = dict
                    .get(b"Obj")
                    .map_err(|_| ())?
                    .as_reference()
                    .map_err(|_| ())?;
                if removed_sets.1.contains(&obj) {
                    return Ok(false);
                }
                if !matches!(doc.objects.get(&obj), Some(Object::Dictionary(_))) {
                    return Err(());
                }
                return Ok(true);
            }
            if typ == b"MCR" {
                return page.map(|p| !removed_sets.0.contains(&p)).ok_or(());
            }
            let is_root = typ == b"StructTreeRoot";
            let had_kids = dict.has(b"K");
            if let Ok(kids) = dict.get_mut(b"K")
                && !prune_node(kids, doc, removed_sets, page, visited, discarded, depth + 1)?
            {
                dict.remove(b"K");
            }
            if page.is_some_and(|p| removed_sets.0.contains(&p)) {
                if dict.has(b"K") {
                    return Err(());
                } else {
                    return Ok(false);
                }
            }
            Ok(is_root || !had_kids || dict.has(b"K"))
        }
        _ => Err(()),
    }
}

fn prune_parent_tree(
    value: &mut Object,
    doc: &mut Document,
    removed_keys: &HashSet<i64>,
    discarded: &HashSet<ObjectId>,
    visited: &HashSet<ObjectId>,
    seen: &mut HashSet<ObjectId>,
    depth: usize,
) -> Result<(), ()> {
    if depth >= 128 {
        return Err(());
    }
    if let Object::Reference(id) = value {
        let id = *id;
        if !seen.insert(id) {
            return Err(());
        }
        let mut obj = doc.objects.get(&id).cloned().ok_or(())?;
        prune_parent_tree(
            &mut obj,
            doc,
            removed_keys,
            discarded,
            visited,
            seen,
            depth + 1,
        )?;
        doc.objects.insert(id, obj);
        return Ok(());
    }
    let Object::Dictionary(dict) = value else {
        return Err(());
    };
    if let Ok(nums) = dict.get_mut(b"Nums") {
        *nums = resolve(doc, nums).cloned().ok_or(())?;
        let Object::Array(items) = nums else {
            return Err(());
        };
        if items.len() % 2 != 0 {
            return Err(());
        }
        let mut out = Vec::new();
        for pair in items.as_chunks::<2>().0 {
            let key = pair[0].as_i64().map_err(|_| ())?;
            if !removed_keys.contains(&key) {
                let mut val = pair[1].clone();
                clean_parent_value(&mut val, doc, discarded, visited, &mut HashSet::new(), 0)?;
                out.extend([pair[0].clone(), val]);
            }
        }
        *items = out;
    }
    if let Ok(kids) = dict.get_mut(b"Kids") {
        *kids = resolve(doc, kids).cloned().ok_or(())?;
        let Object::Array(items) = kids else {
            return Err(());
        };
        for kid in items {
            prune_parent_tree(kid, doc, removed_keys, discarded, visited, seen, depth + 1)?;
        }
    }
    // Number-tree limits may become stale; omitting them is valid on the root only.
    dict.remove(b"Limits");
    Ok(())
}
fn clean_parent_value(
    value: &mut Object,
    doc: &mut Document,
    discarded: &HashSet<ObjectId>,
    visited: &HashSet<ObjectId>,
    seen: &mut HashSet<ObjectId>,
    depth: usize,
) -> Result<(), ()> {
    if depth >= 128 {
        return Err(());
    }
    match value {
        Object::Reference(id) if discarded.contains(id) => *value = Object::Null,
        Object::Reference(id) if matches!(doc.objects.get(id), Some(Object::Array(_))) => {
            let id = *id;
            if !seen.insert(id) {
                return Err(());
            }
            let mut object = doc.objects.get(&id).cloned().ok_or(())?;
            clean_parent_value(&mut object, doc, discarded, visited, seen, depth + 1)?;
            doc.objects.insert(id, object);
        }
        Object::Array(items) => {
            for item in items {
                clean_parent_value(item, doc, discarded, visited, seen, depth + 1)?;
            }
        }
        Object::Reference(id) if visited.contains(id) => {}
        Object::Null => {}
        _ => return Err(()),
    }
    Ok(())
}

fn number_limits(
    value: &mut Object,
    doc: &mut Document,
    seen: &mut HashSet<ObjectId>,
    depth: usize,
) -> Result<Option<(i64, i64)>, ()> {
    if depth >= 128 {
        return Err(());
    }
    if let Object::Reference(id) = value {
        let id = *id;
        if !seen.insert(id) {
            return Err(());
        }
        let mut object = doc.objects.get(&id).cloned().ok_or(())?;
        let result = number_limits(&mut object, doc, seen, depth)?;
        doc.objects.insert(id, object);
        return Ok(result);
    }
    let Object::Dictionary(dict) = value else {
        return Err(());
    };
    let mut keys = Vec::new();
    if let Ok(Object::Array(nums)) = dict.get(b"Nums") {
        for pair in nums.as_chunks::<2>().0 {
            keys.push(pair[0].as_i64().map_err(|_| ())?);
        }
    }
    if let Ok(Object::Array(kids)) = dict.get_mut(b"Kids") {
        let mut retained = Vec::new();
        for mut kid in std::mem::take(kids) {
            if let Some((first, last)) = number_limits(&mut kid, doc, seen, depth + 1)? {
                keys.extend([first, last]);
                retained.push(kid);
            }
        }
        *kids = retained;
    }
    if let (Some(first), Some(last)) = (keys.iter().min(), keys.iter().max()) {
        let bounds = (*first, *last);
        if depth == 0 {
            dict.remove(b"Limits");
        } else {
            dict.set(
                "Limits",
                vec![Object::Integer(bounds.0), Object::Integer(bounds.1)],
            );
        }
        Ok(Some(bounds))
    } else {
        dict.remove(b"Limits");
        Ok(None)
    }
}

// IDTree is a name tree whose values are structure elements. Keep the keys and
// bounds of surviving entries, including in indirectly stored arrays.
fn prune_id_tree(
    value: &mut Object,
    doc: &mut Document,
    discarded: &HashSet<ObjectId>,
    visited: &HashSet<ObjectId>,
    seen: &mut HashSet<ObjectId>,
    depth: usize,
) -> Result<Option<(Object, Object)>, ()> {
    if depth >= 128 {
        return Err(());
    }
    if let Object::Reference(id) = value {
        let id = *id;
        if !seen.insert(id) {
            return Err(());
        }
        let mut object = doc.objects.get(&id).cloned().ok_or(())?;
        let bounds = prune_id_tree(&mut object, doc, discarded, visited, seen, depth)?;
        doc.objects.insert(id, object);
        return Ok(bounds);
    }
    let Object::Dictionary(dict) = value else {
        return Err(());
    };
    let mut keys = Vec::new();
    if let Ok(names) = dict.get_mut(b"Names") {
        *names = resolve(doc, names).cloned().ok_or(())?;
        let Object::Array(items) = names else {
            return Err(());
        };
        if items.len() % 2 != 0 {
            return Err(());
        }
        let mut out = Vec::new();
        for pair in items.as_chunks::<2>().0 {
            if !matches!(pair[0], Object::String(_, _)) {
                return Err(());
            }
            let id = pair[1].as_reference().map_err(|_| ())?;
            if !visited.contains(&id) {
                return Err(());
            }
            if !discarded.contains(&id) {
                keys.push(pair[0].clone());
                out.extend_from_slice(pair);
            }
        }
        *items = out;
    }
    if let Ok(kids) = dict.get_mut(b"Kids") {
        *kids = resolve(doc, kids).cloned().ok_or(())?;
        let Object::Array(items) = kids else {
            return Err(());
        };
        let mut out = Vec::new();
        for mut kid in std::mem::take(items) {
            if let Some((first, last)) =
                prune_id_tree(&mut kid, doc, discarded, visited, seen, depth + 1)?
            {
                keys.extend([first, last]);
                out.push(kid);
            }
        }
        *items = out;
    }
    keys.sort_by(|a, b| match (a, b) {
        (Object::String(a, _), Object::String(b, _)) => a.cmp(b),
        _ => std::cmp::Ordering::Equal,
    });
    if let (Some(first), Some(last)) = (keys.first(), keys.last()) {
        let bounds = (first.clone(), last.clone());
        if depth == 0 {
            dict.remove(b"Limits");
        } else {
            dict.set("Limits", vec![bounds.0.clone(), bounds.1.clone()]);
        }
        Ok(Some(bounds))
    } else {
        dict.remove(b"Limits");
        Ok(None)
    }
}
