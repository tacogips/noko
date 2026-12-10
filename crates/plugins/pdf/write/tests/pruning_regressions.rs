use lopdf::{Object, dictionary};
use noko_plugin_pdf_core::{
    Limits,
    load::{load_document, page_ids},
    synth,
};
use noko_plugin_pdf_write::delete_pages_with_warnings;

#[test]
fn tags_and_parent_tree_retain_only_kept_pages() {
    let limits = Limits::default();
    let mut input = load_document(&synth::simple(3, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&input);
    let root = input
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    let tree = input
        .doc
        .add_object(dictionary! { "Type" => "StructTreeRoot" });
    let mut elements = Vec::new();
    let mut nums = Vec::new();
    for (index, page) in pages.iter().enumerate() {
        input
            .doc
            .get_dictionary_mut(*page)
            .unwrap()
            .set("StructParents", index as i64);
        let item = input.doc.add_object(dictionary! { "Type" => "StructElem", "S" => "P", "P" => tree, "Pg" => *page, "K" => 0, "Alt" => Object::string_literal(format!("tag-{index}")) });
        elements.push(Object::Reference(item));
        nums.push(Object::Integer(index as i64));
        nums.push(Object::Array(vec![Object::Reference(item)]));
    }
    let annotation = input
        .doc
        .add_object(dictionary! { "Type" => "Annot", "Subtype" => "Link", "StructParent" => 10 });
    input
        .doc
        .get_dictionary_mut(pages[0])
        .unwrap()
        .set("Annots", vec![Object::Reference(annotation)]);
    let link = input.doc.add_object(dictionary! { "Type" => "StructElem", "S" => "Link", "P" => tree, "Pg" => pages[0], "K" => dictionary! { "Type" => "OBJR", "Obj" => annotation } });
    elements.push(Object::Reference(link));
    nums.push(Object::Integer(10));
    nums.push(Object::Reference(link));
    let first = elements[0].as_reference().unwrap();
    input.doc.get_dictionary_mut(first).unwrap().set(
        "K",
        vec![Object::Dictionary(
            dictionary! { "Type" => "MCR", "MCID" => 0 },
        )],
    );
    let parent_tree = input.doc.add_object(dictionary! { "Nums" => nums });
    let d = input.doc.get_dictionary_mut(tree).unwrap();
    d.set("K", elements);
    d.set("ParentTree", parent_tree);
    let catalog = input.doc.get_dictionary_mut(root).unwrap();
    catalog.set("StructTreeRoot", tree);
    catalog.set("MarkInfo", dictionary! { "Marked" => true });
    let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
    assert!(result.warnings.is_empty());
    let output = load_document(&result.output, &limits, None, false).unwrap();
    let dict = output.doc.get_dictionary(tree).unwrap();
    assert_eq!(dict.get(b"K").unwrap().as_array().unwrap().len(), 3);
    assert!(!dict.has(b"Limits"));
    assert!(output.doc.get_dictionary(root).unwrap().has(b"MarkInfo"));
    assert_eq!(
        output
            .doc
            .get_dictionary(parent_tree)
            .unwrap()
            .get(b"Nums")
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        6
    );
    assert!(!result.output.windows(5).any(|w| w == b"tag-1"));
}

#[test]
fn promotes_kept_outline_children_and_warns_on_malformed_links() {
    let limits = Limits::default();
    let mut input = load_document(&synth::simple(3, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&input);
    let root = input
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    let outline = input.doc.add_object(dictionary! { "Type" => "Outlines" });
    let parent = input.doc.add_object(dictionary! { "Title" => Object::string_literal("removed"), "Parent" => outline, "Dest" => vec![Object::Reference(pages[1]), Object::Name(b"Fit".to_vec())] });
    let child = input.doc.add_object(dictionary! { "Title" => Object::string_literal("kept"), "Parent" => parent, "Dest" => vec![Object::Reference(pages[2]), Object::Name(b"Fit".to_vec())], "Next" => 42 });
    input
        .doc
        .get_dictionary_mut(parent)
        .unwrap()
        .set("First", child);
    input
        .doc
        .get_dictionary_mut(outline)
        .unwrap()
        .set("First", parent);
    input
        .doc
        .get_dictionary_mut(root)
        .unwrap()
        .set("Outlines", outline);
    let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
    assert!(!result.warnings.is_empty());
    let output = load_document(&result.output, &limits, None, false).unwrap();
    let dict = output.doc.get_dictionary(outline).unwrap();
    assert_eq!(dict.get(b"First").unwrap().as_reference().unwrap(), child);
    assert_eq!(dict.get(b"Last").unwrap().as_reference().unwrap(), child);
    assert_eq!(dict.get(b"Count").unwrap().as_i64().unwrap(), 1);
    assert_eq!(
        output
            .doc
            .get_dictionary(child)
            .unwrap()
            .get(b"Parent")
            .unwrap()
            .as_reference()
            .unwrap(),
        outline
    );
}

#[test]
fn malformed_direct_outline_first_is_dropped_with_warning() {
    let limits = Limits::default();
    for mode in 0..3 {
        let mut input = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
        let root = input
            .doc
            .trailer
            .get(b"Root")
            .unwrap()
            .as_reference()
            .unwrap();
        let mut outline = dictionary! { "Type" => "Outlines" };
        if mode < 2 {
            outline.set("Last", 12);
        }
        if mode == 0 {
            outline.set("First", 42);
        }
        input
            .doc
            .get_dictionary_mut(root)
            .unwrap()
            .set("Outlines", outline);
        let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
        assert!(!result.warnings.is_empty());
        let output = load_document(&result.output, &limits, None, false).unwrap();
        let outline_id = output
            .doc
            .get_dictionary(root)
            .unwrap()
            .get(b"Outlines")
            .unwrap()
            .as_reference()
            .unwrap();
        assert!(!output.doc.get_dictionary(outline_id).unwrap().has(b"First"));
    }
}

#[test]
fn id_tree_cannot_retain_removed_element() {
    let limits = Limits::default();
    let mut input = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&input);
    let root = input
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    let tree = input
        .doc
        .add_object(dictionary! { "Type" => "StructTreeRoot" });
    let kept = input.doc.add_object(
        dictionary! { "Type" => "StructElem", "P" => tree, "Pg" => pages[0], "K" => 0 },
    );
    let removed = input.doc.add_object(dictionary! { "Type" => "StructElem", "P" => tree, "Pg" => pages[1], "K" => 0, "Alt" => Object::string_literal("private-removed-tag") });
    let index = input.doc.add_object(dictionary! { "Names" => vec![Object::string_literal("removed"), Object::Reference(removed)] });
    let dict = input.doc.get_dictionary_mut(tree).unwrap();
    dict.set(
        "K",
        vec![Object::Reference(kept), Object::Reference(removed)],
    );
    dict.set("IDTree", index);
    let catalog = input.doc.get_dictionary_mut(root).unwrap();
    catalog.set("StructTreeRoot", tree);
    catalog.set("MarkInfo", dictionary! { "Marked" => true });
    let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
    assert!(result.warnings.is_empty());
    assert!(
        !result
            .output
            .windows(b"private-removed-tag".len())
            .any(|w| w == b"private-removed-tag")
    );
}

#[test]
fn malformed_outline_values_and_dangling_first_are_dropped_with_warning() {
    let limits = Limits::default();
    for dangling_first in [false, true] {
        let mut input = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
        let root = input
            .doc
            .trailer
            .get(b"Root")
            .unwrap()
            .as_reference()
            .unwrap();
        let outlines = if dangling_first {
            let id = input.doc.add_object(dictionary! {
                "Type" => "Outlines",
                "First" => Object::Reference((999_999, 0)),
            });
            Object::Reference(id)
        } else {
            Object::Integer(42)
        };
        input
            .doc
            .get_dictionary_mut(root)
            .unwrap()
            .set("Outlines", outlines);

        let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
        assert!(!result.warnings.is_empty());
        let output = load_document(&result.output, &limits, None, false).unwrap();
        let catalog = output.doc.get_dictionary(root).unwrap();
        if dangling_first {
            let outline_id = catalog.get(b"Outlines").unwrap().as_reference().unwrap();
            assert!(!output.doc.get_dictionary(outline_id).unwrap().has(b"First"));
        } else {
            assert!(!catalog.has(b"Outlines"));
        }
    }
}

#[test]
fn outline_structure_references_cannot_retain_removed_tags() {
    let limits = Limits::default();
    for (fallback, reference_kept) in [(false, false), (true, false), (true, true)] {
        let mut input = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
        let pages = page_ids(&input);
        let root = input
            .doc
            .trailer
            .get(b"Root")
            .unwrap()
            .as_reference()
            .unwrap();
        let tree = input
            .doc
            .add_object(dictionary! { "Type" => "StructTreeRoot" });
        let kept = input.doc.add_object(
            dictionary! { "Type" => "StructElem", "P" => tree, "Pg" => pages[0], "K" => 0 },
        );
        let removed = input.doc.add_object(dictionary! { "Type" => "StructElem", "P" => tree, "Pg" => pages[1], "K" => 0, "Alt" => Object::string_literal("private-outline-tag") });
        let index = input.doc.add_object(dictionary! { "Names" => vec![Object::string_literal("removed"), Object::Reference(removed)] });
        let tree_dict = input.doc.get_dictionary_mut(tree).unwrap();
        tree_dict.set(
            "K",
            vec![Object::Reference(kept), Object::Reference(removed)],
        );
        if fallback {
            tree_dict.set("IDTree", index);
            tree_dict.set(
                "ParentTree",
                dictionary! { "Nums" => vec![Object::Integer(7)] },
            );
        }
        let outlines = input.doc.add_object(dictionary! { "Type" => "Outlines" });
        // On fallback, even a reference to a kept element retains the old root via /P.
        let item = input.doc.add_object(dictionary! { "Title" => Object::string_literal("kept bookmark"), "Parent" => outlines, "Dest" => vec![Object::Reference(pages[0]), Object::Name(b"Fit".to_vec())], "SE" => if reference_kept { kept } else { removed } });
        input
            .doc
            .get_dictionary_mut(outlines)
            .unwrap()
            .set("First", item);
        let catalog = input.doc.get_dictionary_mut(root).unwrap();
        catalog.set("StructTreeRoot", tree);
        catalog.set("MarkInfo", dictionary! { "Marked" => true });
        catalog.set("Outlines", outlines);
        let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
        assert_eq!(!result.warnings.is_empty(), fallback);
        assert!(
            !result
                .output
                .windows(b"private-outline-tag".len())
                .any(|w| w == b"private-outline-tag")
        );
        let output = load_document(&result.output, &limits, None, false).unwrap();
        assert!(!output.doc.get_dictionary(item).unwrap().has(b"SE"));
        assert_eq!(
            output
                .doc
                .get_dictionary(root)
                .unwrap()
                .has(b"StructTreeRoot"),
            !fallback
        );
    }
}

#[test]
fn orphaned_structure_element_cannot_leak_removed_page_content() {
    let limits = Limits::default();
    let marker = b"UNIQUE_REMOVED_PAGE_CONTENT_MARKER_8492";
    for (fallback, typed) in [(false, false), (false, true), (true, false), (true, true)] {
        let mut input = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
        let pages = page_ids(&input);
        let root = input
            .doc
            .trailer
            .get(b"Root")
            .unwrap()
            .as_reference()
            .unwrap();
        let content = marker.repeat(20);
        let mut stream = lopdf::Stream::new(dictionary! {}, content.clone());
        stream.compress().unwrap();
        assert_eq!(
            stream.dict.get(b"Filter").unwrap().as_name().unwrap(),
            b"FlateDecode"
        );
        assert_eq!(stream.decompressed_content().unwrap(), content);
        let stream_id = input.doc.add_object(stream);
        input
            .doc
            .get_dictionary_mut(pages[1])
            .unwrap()
            .set("Contents", stream_id);
        let tree = input
            .doc
            .add_object(dictionary! { "Type" => "StructTreeRoot" });
        let kept = input.doc.add_object(
            dictionary! { "Type" => "StructElem", "P" => tree, "Pg" => pages[0], "K" => 0 },
        );
        let mut orphan = dictionary! { "Pg" => pages[1], "Alt" => Object::string_literal("PRIVATE_ORPHAN_TAG"), "K" => vec![Object::Dictionary(dictionary! { "Type" => "MCR", "Stm" => stream_id })] };
        if typed {
            orphan.set("Type", "StructElem");
        }
        let element = input.doc.add_object(orphan);
        input
            .doc
            .get_dictionary_mut(pages[1])
            .unwrap()
            .set("StructParents", 1);
        let parent_tree = input.doc.add_object(dictionary! {
            "Nums" => vec![Object::Integer(1), Object::Array(vec![Object::Reference(element)])],
        });
        input
            .doc
            .get_dictionary_mut(tree)
            .unwrap()
            .set("ParentTree", parent_tree);
        if fallback {
            let tree_dict = input.doc.get_dictionary_mut(tree).unwrap();
            tree_dict.set("K", 42);
        } else {
            input.doc.get_dictionary_mut(tree).unwrap().set("K", kept);
        }
        let outline = input.doc.add_object(dictionary! { "Type" => "Outlines" });
        let item = input.doc.add_object(dictionary! { "Title" => Object::string_literal("keep"), "Parent" => outline, "SE" => element });
        let sibling = input.doc.add_object(dictionary! { "Title" => Object::string_literal("sibling"), "Parent" => outline, "SE" => element, "Prev" => item });
        let nested = input.doc.add_object(dictionary! { "Title" => Object::string_literal("nested"), "Parent" => item, "SE" => element });
        input
            .doc
            .get_dictionary_mut(item)
            .unwrap()
            .set("Next", sibling);
        input
            .doc
            .get_dictionary_mut(item)
            .unwrap()
            .set("First", nested);
        input
            .doc
            .get_dictionary_mut(item)
            .unwrap()
            .set("Last", nested);
        input
            .doc
            .get_dictionary_mut(outline)
            .unwrap()
            .set("First", item);
        input
            .doc
            .get_dictionary_mut(outline)
            .unwrap()
            .set("Last", sibling);
        let catalog = input.doc.get_dictionary_mut(root).unwrap();
        catalog.set("StructTreeRoot", tree);
        catalog.set("Outlines", outline);
        let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
        assert_eq!(
            !result.warnings.is_empty(),
            fallback,
            "{:?}",
            result.warnings
        );
        assert!(!result.output.windows(marker.len()).any(|w| w == marker));
        assert!(
            !result
                .output
                .windows(b"PRIVATE_ORPHAN_TAG".len())
                .any(|w| w == b"PRIVATE_ORPHAN_TAG")
        );
        let output = load_document(&result.output, &limits, None, false).unwrap();
        for alias in [item, sibling, nested] {
            assert!(!output.doc.get_dictionary(alias).unwrap().has(b"SE"));
        }
        for object in output.doc.objects.values() {
            if let Object::Stream(stream) = object {
                let data = stream
                    .decompressed_content()
                    .unwrap_or_else(|_| stream.content.clone());
                assert!(!data.windows(marker.len()).any(|w| w == marker));
            }
        }
    }
}

#[test]
fn indirect_parent_arrays_id_tree_and_refs_are_pruned_without_fallback() {
    let limits = Limits::default();
    let mut input = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&input);
    let root = input
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    let tree = input
        .doc
        .add_object(dictionary! { "Type" => "StructTreeRoot" });
    let kept = input.doc.add_object(
        dictionary! { "Type" => "StructElem", "P" => tree, "Pg" => pages[0], "K" => 0 },
    );
    let removed = input.doc.add_object(dictionary! { "Type" => "StructElem", "P" => tree, "Pg" => pages[1], "K" => 0, "Alt" => Object::string_literal("REMOVED_STRUCT_SECRET") });
    let refs = input
        .doc
        .add_object(vec![Object::Reference(kept), Object::Reference(removed)]);
    input.doc.get_dictionary_mut(kept).unwrap().set("Ref", refs);
    input
        .doc
        .get_dictionary_mut(pages[0])
        .unwrap()
        .set("StructParents", 0);
    input
        .doc
        .get_dictionary_mut(pages[1])
        .unwrap()
        .set("StructParents", 1);
    let nums = input.doc.add_object(vec![
        Object::Integer(0),
        Object::Array(vec![Object::Reference(kept)]),
        Object::Integer(1),
        Object::Array(vec![Object::Reference(removed)]),
    ]);
    let leaf = input.doc.add_object(dictionary! { "Nums" => nums });
    let kids = input.doc.add_object(vec![Object::Reference(leaf)]);
    let parent = input.doc.add_object(dictionary! { "Kids" => kids });
    let index = input.doc.add_object(dictionary! { "Names" => vec![Object::string_literal("keep"), Object::Reference(kept), Object::string_literal("remove"), Object::Reference(removed)] });
    let dict = input.doc.get_dictionary_mut(tree).unwrap();
    dict.set(
        "K",
        vec![Object::Reference(kept), Object::Reference(removed)],
    );
    dict.set("ParentTree", parent);
    dict.set("IDTree", index);
    let inline = dictionary! { "Type" => "StructElem", "Pg" => pages[0], "K" => 0, "Ref" => vec![Object::Reference(kept), Object::Reference(removed)] };
    if let Object::Array(items) = dict.get_mut(b"K").unwrap() {
        items.push(Object::Dictionary(inline));
    } else {
        panic!("expected structure children");
    }
    input
        .doc
        .get_dictionary_mut(root)
        .unwrap()
        .set("StructTreeRoot", tree);
    let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
    assert!(result.warnings.is_empty(), "{:?}", result.warnings);
    let output = load_document(&result.output, &limits, None, false).unwrap();
    let kids = output
        .doc
        .get_dictionary(tree)
        .unwrap()
        .get(b"K")
        .unwrap()
        .as_array()
        .unwrap();
    let inline = kids[1].as_dict().unwrap();
    assert_eq!(
        inline.get(b"Ref").unwrap().as_array().unwrap(),
        &[Object::Reference(kept)]
    );
    assert_eq!(
        output
            .doc
            .get_dictionary(kept)
            .unwrap()
            .get(b"Ref")
            .unwrap()
            .as_array()
            .unwrap(),
        &[Object::Reference(kept)]
    );
    assert_eq!(
        output
            .doc
            .get_dictionary(index)
            .unwrap()
            .get(b"Names")
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert_eq!(
        output
            .doc
            .get_dictionary(leaf)
            .unwrap()
            .get(b"Nums")
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert!(
        !result
            .output
            .windows(b"REMOVED_STRUCT_SECRET".len())
            .any(|w| w == b"REMOVED_STRUCT_SECRET")
    );
}

#[test]
fn id_tree_only_structure_element_forces_safe_fallback() {
    let limits = Limits::default();
    let mut input = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&input);
    let root = input
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    let tree = input
        .doc
        .add_object(dictionary! { "Type" => "StructTreeRoot" });
    let kept = input
        .doc
        .add_object(dictionary! { "Type" => "StructElem", "Pg" => pages[0], "K" => 0 });
    let secret = b"ID_TREE_ONLY_PRIVATE";
    let removed = input.doc.add_object(dictionary! { "Type" => "StructElem", "Pg" => pages[1], "Alt" => Object::string_literal(secret.to_vec()) });
    let index = input.doc.add_object(dictionary! { "Names" => vec![Object::string_literal("private"), Object::Reference(removed)] });
    let dict = input.doc.get_dictionary_mut(tree).unwrap();
    dict.set("K", kept);
    dict.set("IDTree", index);
    let outline = input.doc.add_object(dictionary! { "Type" => "Outlines" });
    let item = input.doc.add_object(dictionary! { "Title" => Object::string_literal("keep"), "Parent" => outline, "SE" => removed });
    input
        .doc
        .get_dictionary_mut(outline)
        .unwrap()
        .set("First", item);
    let catalog = input.doc.get_dictionary_mut(root).unwrap();
    catalog.set("StructTreeRoot", tree);
    catalog.set("Outlines", outline);
    let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
    assert!(!result.warnings.is_empty());
    assert!(!result.output.windows(secret.len()).any(|w| w == secret));
    let output = load_document(&result.output, &limits, None, false).unwrap();
    assert!(!output.doc.get_dictionary(item).unwrap().has(b"SE"));
}
