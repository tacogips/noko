use lopdf::{Object, dictionary};
use noko_plugin_pdf_core::{
    Limits,
    load::{load_document, page_ids},
    synth,
};
use noko_plugin_pdf_write::delete_pages_with_warnings;

fn binary(value: u8) -> Object {
    Object::string_literal(vec![value])
}

#[test]
fn name_tree_limits_use_raw_binary_keys() {
    let limits = Limits::default();
    let mut input = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let root = input
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    let leaf = input.doc.add_object(dictionary! { "Names" => vec![binary(0xff), Object::Integer(1), binary(0x80), Object::Integer(2)] });
    let tree = input
        .doc
        .add_object(dictionary! { "Kids" => vec![Object::Reference(leaf)] });
    input
        .doc
        .get_dictionary_mut(root)
        .unwrap()
        .set("Names", dictionary! { "JavaScript" => tree });
    let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
    let output = load_document(&result.output, &limits, None, false).unwrap();
    assert_eq!(
        output
            .doc
            .get_dictionary(leaf)
            .unwrap()
            .get(b"Limits")
            .unwrap()
            .as_array()
            .unwrap(),
        &[binary(0x80), binary(0xff)]
    );
}

#[test]
fn nested_id_tree_limits_use_raw_binary_keys() {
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
    let first = input.doc.add_object(
        dictionary! { "Type" => "StructElem", "P" => tree, "Pg" => pages[0], "K" => 0 },
    );
    let second = input.doc.add_object(
        dictionary! { "Type" => "StructElem", "P" => tree, "Pg" => pages[0], "K" => 0 },
    );
    let leaf = input.doc.add_object(dictionary! { "Names" => vec![binary(0xff), Object::Reference(first), binary(0x80), Object::Reference(second)] });
    let middle = input
        .doc
        .add_object(dictionary! { "Kids" => vec![Object::Reference(leaf)] });
    let index = input
        .doc
        .add_object(dictionary! { "Kids" => vec![Object::Reference(middle)] });
    let dict = input.doc.get_dictionary_mut(tree).unwrap();
    dict.set(
        "K",
        vec![Object::Reference(first), Object::Reference(second)],
    );
    dict.set("IDTree", index);
    input
        .doc
        .get_dictionary_mut(root)
        .unwrap()
        .set("StructTreeRoot", tree);
    let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
    let output = load_document(&result.output, &limits, None, false).unwrap();
    for id in [leaf, middle] {
        assert_eq!(
            output
                .doc
                .get_dictionary(id)
                .unwrap()
                .get(b"Limits")
                .unwrap()
                .as_array()
                .unwrap(),
            &[binary(0x80), binary(0xff)]
        );
    }
    assert!(!output.doc.get_dictionary(index).unwrap().has(b"Limits"));
}

#[test]
fn malformed_structure_k_preserves_shared_non_structure_owners() {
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
    let objects: Vec<_> = (0..4)
        .map(|n| input.doc.add_object(dictionary! { "Marker" => n }))
        .collect();
    let annotation = input.doc.add_object(dictionary! {
        "Type" => "Annot", "Subtype" => "Text", "Shared" => objects[0]
    });
    input
        .doc
        .get_dictionary_mut(pages[0])
        .unwrap()
        .set("Annots", vec![Object::Reference(annotation)]);
    let outline = input.doc.add_object(dictionary! { "Type" => "Outlines" });
    let item = input.doc.add_object(dictionary! { "Title" => Object::string_literal("kept"), "Parent" => outline, "Shared" => objects[1] });
    input
        .doc
        .get_dictionary_mut(outline)
        .unwrap()
        .set("First", item);
    let acroform = input
        .doc
        .add_object(dictionary! { "Fields" => Vec::<Object>::new(), "Shared" => objects[2] });
    let name_tree = input.doc.add_object(dictionary! { "Names" => vec![Object::string_literal("key"), Object::Reference(objects[3])] });
    let mut children: Vec<_> = objects.iter().map(|id| Object::Reference(*id)).collect();
    children.push(Object::string_literal("invalid child"));
    let tree = input
        .doc
        .add_object(dictionary! { "Type" => "StructTreeRoot", "K" => children });
    let catalog = input.doc.get_dictionary_mut(root).unwrap();
    catalog.set("StructTreeRoot", tree);
    catalog.set("Outlines", outline);
    catalog.set("AcroForm", acroform);
    catalog.set("Names", dictionary! { "JavaScript" => name_tree });
    let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
    assert!(!result.warnings.is_empty());
    let output = load_document(&result.output, &limits, None, false).unwrap();
    for id in objects {
        assert!(
            output.doc.get_dictionary(id).is_ok(),
            "shared object {id:?} was removed"
        );
    }
    assert!(
        output
            .doc
            .get_dictionary(annotation)
            .unwrap()
            .has(b"Shared")
    );
    assert!(output.doc.get_dictionary(item).unwrap().has(b"Shared"));
    assert!(output.doc.get_dictionary(acroform).unwrap().has(b"Shared"));
    assert_eq!(
        output
            .doc
            .get_dictionary(name_tree)
            .unwrap()
            .get(b"Names")
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        2
    );
}

#[test]
fn javascript_and_appearance_name_tree_limits_are_recomputed() {
    let limits = Limits::default();
    let mut input = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let root = input
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    let mut roots = Vec::new();
    let mut leaves = Vec::new();
    for _ in 0..2 {
        let leaf = input.doc.add_object(dictionary! { "Names" => vec![Object::string_literal("a"), Object::Integer(1), Object::string_literal("z"), Object::Integer(2)], "Limits" => vec![Object::string_literal("bad"), Object::string_literal("bad")] });
        let tree = input
            .doc
            .add_object(dictionary! { "Kids" => vec![Object::Reference(leaf)] });
        roots.push(tree);
        leaves.push(leaf);
    }
    input.doc.get_dictionary_mut(root).unwrap().set(
        "Names",
        dictionary! { "JavaScript" => roots[0], "AP" => roots[1] },
    );
    let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
    let output = load_document(&result.output, &limits, None, false).unwrap();
    for leaf in leaves {
        assert_eq!(
            output
                .doc
                .get_dictionary(leaf)
                .unwrap()
                .get(b"Limits")
                .unwrap()
                .as_array()
                .unwrap(),
            &[Object::string_literal("a"), Object::string_literal("z")]
        );
    }
}

#[test]
fn legacy_dests_dictionary_and_embedded_files_are_pruned_together() {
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
    let file = input
        .doc
        .add_object(dictionary! { "Type" => "Filespec", "F" => Object::string_literal("private") });
    input
        .doc
        .get_dictionary_mut(pages[1])
        .unwrap()
        .set("AF", vec![Object::Reference(file)]);
    let embedded = input.doc.add_object(
        dictionary! { "Names" => vec![Object::string_literal("private"), Object::Reference(file)] },
    );
    let catalog = input.doc.get_dictionary_mut(root).unwrap();
    catalog.set("Names", dictionary! { "EmbeddedFiles" => embedded });
    catalog.set("Dests", dictionary! { "keep" => vec![Object::Reference(pages[0]), Object::Name(b"Fit".to_vec())], "remove" => vec![Object::Reference(pages[1]), Object::Name(b"Fit".to_vec())] });
    let result = delete_pages_with_warnings(input, &[2], &limits).unwrap();
    let output = load_document(&result.output, &limits, None, false).unwrap();
    let dests = output
        .doc
        .get_dictionary(root)
        .unwrap()
        .get(b"Dests")
        .unwrap()
        .as_dict()
        .unwrap();
    assert!(dests.has(b"keep"));
    assert!(!dests.has(b"remove"));
    assert!(!output.doc.objects.contains_key(&file));
}
