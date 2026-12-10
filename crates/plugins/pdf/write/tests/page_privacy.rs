use lopdf::{Object, Stream, dictionary};
use noko_plugin_pdf_core::{
    Limits,
    load::{load_document, page_ids},
    synth,
};
use noko_plugin_pdf_write::extract_pages;

#[test]
fn extracting_form_page_removes_other_field_values_and_appearances() {
    let limits = Limits::default();
    let mut doc = load_document(&synth::simple(3, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&doc);
    let mut fields = Vec::new();
    for (index, page) in pages.iter().enumerate() {
        let secret = format!("PRIVATE_FORM_VALUE_{}", index + 1);
        let mut appearance_stream = Stream::new(dictionary! {}, secret.as_bytes().to_vec());
        appearance_stream.compress().unwrap();
        let appearance = doc.doc.add_object(appearance_stream);
        let widget = doc.doc.add_object(dictionary! { "Type" => "Annot", "Subtype" => "Widget", "P" => *page, "AP" => dictionary! { "N" => appearance } });
        let field = doc.doc.add_object(dictionary! { "FT" => "Tx", "T" => Object::string_literal(format!("field{index}")), "V" => Object::string_literal(secret), "Kids" => vec![Object::Reference(widget)] });
        doc.doc
            .get_dictionary_mut(widget)
            .unwrap()
            .set("Parent", field);
        doc.doc
            .get_dictionary_mut(*page)
            .unwrap()
            .set("Annots", vec![Object::Reference(widget)]);
        fields.push(Object::Reference(field));
    }
    let form = doc.doc.add_object(dictionary! { "Fields" => fields });
    let root = doc
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    doc.doc
        .get_dictionary_mut(root)
        .unwrap()
        .set("AcroForm", form);
    let bytes = extract_pages(doc, &[1], &limits).unwrap();
    let output = load_document(&bytes, &limits, None, false).unwrap();
    let catalog = output.doc.get_dictionary(root).unwrap();
    let form = output
        .doc
        .get_dictionary(catalog.get(b"AcroForm").unwrap().as_reference().unwrap())
        .unwrap();
    let kept = form.get(b"Fields").unwrap().as_array().unwrap()[0]
        .as_reference()
        .unwrap();
    assert_eq!(
        output
            .doc
            .get_dictionary(kept)
            .unwrap()
            .get(b"V")
            .unwrap()
            .as_str()
            .unwrap(),
        b"PRIVATE_FORM_VALUE_1"
    );
    for secret in [b"PRIVATE_FORM_VALUE_2".as_slice(), b"PRIVATE_FORM_VALUE_3"] {
        assert!(!bytes.windows(secret.len()).any(|window| window == secret));
        for object in output.doc.objects.values() {
            if let Object::Stream(stream) = object {
                let content = stream
                    .decompressed_content()
                    .unwrap_or_else(|_| stream.content.clone());
                assert!(!content.windows(secret.len()).any(|window| window == secret));
            }
        }
    }
}

#[test]
fn extracting_page_removes_compressed_xfa_data() {
    for direct_form in [false, true] {
        for packet_array in [false, true] {
            let limits = Limits::default();
            let mut doc =
                load_document(&synth::simple(3, "content"), &limits, None, false).unwrap();
            let mut datasets = Stream::new(
                dictionary! {},
                b"PRIVATE_FORM_VALUE_2 PRIVATE_FORM_VALUE_3".to_vec(),
            );
            datasets.compress().unwrap();
            let stream = doc.doc.add_object(datasets);
            let xfa = if packet_array {
                Object::Array(vec![
                    Object::string_literal("datasets"),
                    Object::Reference(stream),
                ])
            } else {
                Object::Reference(stream)
            };
            let form = dictionary! { "Fields" => Vec::<Object>::new(), "XFA" => xfa };
            let form = if direct_form {
                Object::Dictionary(form)
            } else {
                Object::Reference(doc.doc.add_object(form))
            };
            let root = doc
                .doc
                .trailer
                .get(b"Root")
                .unwrap()
                .as_reference()
                .unwrap();
            let catalog = doc.doc.get_dictionary_mut(root).unwrap();
            catalog.set("AcroForm", form);
            catalog.set("NeedsRendering", true);
            let bytes = extract_pages(doc, &[1], &limits).unwrap();
            let output = load_document(&bytes, &limits, None, false).unwrap();
            let catalog = output.doc.get_dictionary(root).unwrap();
            assert!(!catalog.has(b"NeedsRendering"));
            let form = catalog.get(b"AcroForm").unwrap();
            let form = match form {
                Object::Reference(id) => output.doc.get_dictionary(*id).unwrap(),
                Object::Dictionary(form) => form,
                _ => panic!("invalid form"),
            };
            assert!(!form.has(b"XFA"));
            for secret in [b"PRIVATE_FORM_VALUE_2".as_slice(), b"PRIVATE_FORM_VALUE_3"] {
                assert!(!bytes.windows(secret.len()).any(|window| window == secret));
                for object in output.doc.objects.values() {
                    if let Object::Stream(stream) = object {
                        let content = stream
                            .decompressed_content()
                            .unwrap_or_else(|_| stream.content.clone());
                        assert!(!content.windows(secret.len()).any(|window| window == secret));
                    }
                }
            }
        }
    }
}

#[test]
fn links_preserve_kept_and_external_targets() {
    let limits = Limits::default();
    let mut doc = load_document(&synth::simple(3, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&doc);
    let kept = doc.doc.add_object(dictionary! { "Subtype" => "Link", "Dest" => vec![Object::Reference(pages[1]), Object::Name(b"Fit".to_vec())] });
    let removed = doc.doc.add_object(dictionary! { "Subtype" => "Link", "A" => dictionary! { "S" => "GoTo", "D" => vec![Object::Reference(pages[2]), Object::Name(b"Fit".to_vec())] } });
    let uri = doc.doc.add_object(dictionary! { "Subtype" => "Link", "A" => dictionary! { "S" => "URI", "URI" => Object::string_literal("https://example.invalid/") } });
    let launch = doc.doc.add_object(dictionary! { "Subtype" => "Link", "A" => dictionary! { "S" => "Launch", "F" => Object::string_literal("sample.txt") } });
    doc.doc.get_dictionary_mut(pages[0]).unwrap().set(
        "Annots",
        vec![
            Object::Reference(kept),
            Object::Reference(removed),
            Object::Reference(uri),
            Object::Reference(launch),
        ],
    );
    let bytes = extract_pages(doc, &[1, 2], &limits).unwrap();
    let output = load_document(&bytes, &limits, None, false).unwrap();
    assert_eq!(
        output
            .doc
            .get_dictionary(kept)
            .unwrap()
            .get(b"Dest")
            .unwrap()
            .as_array()
            .unwrap()[0]
            .as_reference()
            .unwrap(),
        pages[1]
    );
    assert!(!output.doc.get_dictionary(removed).unwrap().has(b"A"));
    for id in [uri, launch] {
        assert!(output.doc.get_dictionary(id).unwrap().has(b"A"));
    }
}

#[test]
fn prunes_removed_named_destinations_and_page_attachments() {
    let limits = Limits::default();
    let mut doc = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&doc);
    let secret = b"REMOVED_ATTACHMENT_CONTENT";
    let embedded = doc.doc.add_object(Stream::new(
        dictionary! { "Type" => "EmbeddedFile" },
        secret.to_vec(),
    ));
    let file = doc.doc.add_object(dictionary! { "Type" => "Filespec", "F" => Object::string_literal("private.txt"), "EF" => dictionary! { "F" => embedded } });
    doc.doc
        .get_dictionary_mut(pages[1])
        .unwrap()
        .set("AF", vec![Object::Reference(file)]);
    let names = doc.doc.add_object(dictionary! { "Names" => vec![Object::string_literal("private.txt"), Object::Reference(file)] });
    let dests = doc.doc.add_object(dictionary! { "Limits" => vec![Object::string_literal("kept"), Object::string_literal("removed")], "Names" => vec![Object::string_literal("kept"), Object::Array(vec![Object::Reference(pages[0]), Object::Name(b"Fit".to_vec())]), Object::string_literal("removed"), Object::Array(vec![Object::Reference(pages[1]), Object::Name(b"Fit".to_vec())])] });
    let empty_dest = doc.doc.add_object(dictionary! { "Names" => vec![Object::string_literal("removed-only"), Object::Array(vec![Object::Reference(pages[1]), Object::Name(b"Fit".to_vec())])] });
    let dest_root = doc.doc.add_object(dictionary! { "Limits" => vec![Object::string_literal("kept"), Object::string_literal("removed")], "Kids" => vec![Object::Reference(dests), Object::Reference(empty_dest)] });
    let root = doc
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    doc.doc.get_dictionary_mut(root).unwrap().set(
        "Names",
        dictionary! { "Dests" => dest_root, "EmbeddedFiles" => names },
    );
    let kept = doc
        .doc
        .add_object(dictionary! { "Subtype" => "Link", "Dest" => Object::string_literal("kept") });
    let removed = doc.doc.add_object(
        dictionary! { "Subtype" => "Link", "Dest" => Object::string_literal("removed") },
    );
    doc.doc.get_dictionary_mut(pages[0]).unwrap().set(
        "Annots",
        vec![Object::Reference(kept), Object::Reference(removed)],
    );
    let bytes = extract_pages(doc, &[1], &limits).unwrap();
    assert!(!bytes.windows(secret.len()).any(|window| window == secret));
    assert!(
        !bytes
            .windows(b"removed".len())
            .any(|window| window == b"removed")
    );
    let output = load_document(&bytes, &limits, None, false).unwrap();
    assert!(output.doc.get_dictionary(kept).unwrap().has(b"Dest"));
    assert!(!output.doc.get_dictionary(removed).unwrap().has(b"Dest"));
    assert_eq!(
        output
            .doc
            .get_dictionary(dests)
            .unwrap()
            .get(b"Names")
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        2
    );
    let root = output.doc.get_dictionary(dest_root).unwrap();
    assert!(!root.has(b"Limits"));
    assert_eq!(
        root.get(b"Kids").unwrap().as_array().unwrap(),
        &[Object::Reference(dests)]
    );
    let leaf_limits = output
        .doc
        .get_dictionary(dests)
        .unwrap()
        .get(b"Limits")
        .unwrap()
        .as_array()
        .unwrap();
    assert_eq!(leaf_limits[0].as_str().unwrap(), b"kept");
    assert_eq!(leaf_limits[1].as_str().unwrap(), b"kept");
    assert!(!output.doc.objects.contains_key(&empty_dest));
    assert!(!output.doc.objects.contains_key(&file));
}

#[test]
fn direct_field_parents_are_pruned() {
    let limits = Limits::default();
    let mut doc = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&doc);
    let widget = doc
        .doc
        .add_object(dictionary! { "Subtype" => "Widget", "P" => pages[1] });
    doc.doc
        .get_dictionary_mut(pages[1])
        .unwrap()
        .set("Annots", vec![Object::Reference(widget)]);
    let root = doc
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    doc.doc.get_dictionary_mut(root).unwrap().set("AcroForm", dictionary! { "Fields" => vec![Object::Dictionary(dictionary! { "FT" => "Tx", "V" => Object::string_literal("DIRECT_FIELD_PRIVATE"), "Kids" => vec![Object::Reference(widget)] })] });
    let bytes = extract_pages(doc, &[1], &limits).unwrap();
    assert!(
        !bytes
            .windows(b"DIRECT_FIELD_PRIVATE".len())
            .any(|v| v == b"DIRECT_FIELD_PRIVATE")
    );
}

#[test]
fn rejects_removed_page_direct_attachment_with_ambiguous_ownership() {
    let limits = Limits::default();
    let mut doc = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&doc);
    doc.doc.get_dictionary_mut(pages[1]).unwrap().set(
        "AF",
        vec![Object::Dictionary(
            dictionary! { "Type" => "Filespec", "F" => Object::string_literal("private") },
        )],
    );
    let err = extract_pages(doc, &[1], &limits).unwrap_err();
    assert_eq!(err.kind, noko_plugin_pdf_core::ErrorKind::Unsupported);
}

#[test]
fn outline_retains_kept_destinations() {
    let limits = Limits::default();
    let mut doc = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&doc);
    let outline = doc.doc.add_object(dictionary! { "Type" => "Outlines" });
    let keep = doc.doc.add_object(dictionary! { "Title" => Object::string_literal("kept outline"), "Parent" => outline, "Dest" => vec![Object::Reference(pages[0]), Object::Name(b"Fit".to_vec())] });
    let discard = doc.doc.add_object(dictionary! { "Title" => Object::string_literal("removed outline"), "Parent" => outline, "Prev" => keep, "Dest" => vec![Object::Reference(pages[1]), Object::Name(b"Fit".to_vec())] });
    doc.doc
        .get_dictionary_mut(keep)
        .unwrap()
        .set("Next", discard);
    doc.doc
        .get_dictionary_mut(outline)
        .unwrap()
        .set("First", keep);
    doc.doc
        .get_dictionary_mut(outline)
        .unwrap()
        .set("Last", discard);
    let root = doc
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    doc.doc
        .get_dictionary_mut(root)
        .unwrap()
        .set("Outlines", outline);
    let bytes = extract_pages(doc, &[1], &limits).unwrap();
    let result = load_document(&bytes, &limits, None, false).unwrap();
    let list = result.doc.get_dictionary(outline).unwrap();
    assert_eq!(list.get(b"First").unwrap().as_reference().unwrap(), keep);
    assert_eq!(list.get(b"Last").unwrap().as_reference().unwrap(), keep);
    assert!(!result.doc.objects.contains_key(&discard));
    assert!(!result.doc.get_dictionary(keep).unwrap().has(b"Next"));
}

#[test]
fn cyclic_associated_file_arrays_are_rejected_on_either_page() {
    for page_index in 0..2 {
        let limits = Limits::default();
        let mut doc = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
        let pages = page_ids(&doc);
        let id = doc.doc.new_object_id();
        doc.doc
            .objects
            .insert(id, Object::Array(vec![Object::Reference(id)]));
        doc.doc
            .get_dictionary_mut(pages[page_index])
            .unwrap()
            .set("AF", id);
        assert_eq!(
            extract_pages(doc, &[1], &limits).unwrap_err().kind,
            noko_plugin_pdf_core::ErrorKind::Unsupported
        );
    }
}

#[test]
fn cyclic_destination_is_removed() {
    let limits = Limits::default();
    let mut doc = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&doc);
    let first = doc.doc.new_object_id();
    let second = doc.doc.new_object_id();
    doc.doc
        .objects
        .insert(first, Object::Dictionary(dictionary! { "D" => second }));
    doc.doc
        .objects
        .insert(second, Object::Dictionary(dictionary! { "D" => first }));
    let link = doc
        .doc
        .add_object(dictionary! { "Subtype" => "Link", "Dest" => first });
    doc.doc
        .get_dictionary_mut(pages[0])
        .unwrap()
        .set("Annots", vec![Object::Reference(link)]);
    let bytes = extract_pages(doc, &[1], &limits).unwrap();
    let result = load_document(&bytes, &limits, None, false).unwrap();
    assert!(!result.doc.get_dictionary(link).unwrap().has(b"Dest"));
}

#[test]
fn removed_structure_tree_text_is_discarded() {
    let limits = Limits::default();
    let mut doc = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&doc);
    let element = doc.doc.add_object(dictionary! { "Pg" => pages[1], "ActualText" => Object::string_literal("PRIVATE_STRUCTURE_TEXT") });
    let tree = doc
        .doc
        .add_object(dictionary! { "Type" => "StructTreeRoot", "K" => element });
    let root = doc
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    let catalog = doc.doc.get_dictionary_mut(root).unwrap();
    catalog.set("StructTreeRoot", tree);
    catalog.set("MarkInfo", dictionary! { "Marked" => true });
    let bytes = extract_pages(doc, &[1], &limits).unwrap();
    assert!(
        !bytes
            .windows(b"PRIVATE_STRUCTURE_TEXT".len())
            .any(|v| v == b"PRIVATE_STRUCTURE_TEXT")
    );
    let result = load_document(&bytes, &limits, None, false).unwrap();
    let catalog = result.doc.get_dictionary(root).unwrap();
    assert!(catalog.has(b"StructTreeRoot"));
    assert!(catalog.has(b"MarkInfo"));
    assert!(!result.doc.get_dictionary(tree).unwrap().has(b"K"));
}

#[test]
fn embedded_file_name_tree_removes_empty_leaves_and_repairs_limits() {
    let limits = Limits::default();
    let mut input = load_document(&synth::simple(2, "content"), &limits, None, false).unwrap();
    let pages = page_ids(&input);
    let secret = b"PRIVATE_EMBEDDED_CONTENT";
    let stream = input.doc.add_object(Stream::new(
        dictionary! { "Type" => "EmbeddedFile" },
        secret.to_vec(),
    ));
    let removed_file = input
        .doc
        .add_object(dictionary! { "Type" => "Filespec", "EF" => dictionary! { "F" => stream } });
    let kept_file = input.doc.add_object(
        dictionary! { "Type" => "Filespec", "F" => Object::string_literal("keep.txt") },
    );
    input
        .doc
        .get_dictionary_mut(pages[1])
        .unwrap()
        .set("AF", vec![Object::Reference(removed_file)]);
    let removed_leaf = input.doc.add_object(dictionary! { "Names" => vec![Object::string_literal("z"), Object::Reference(removed_file)] });
    let kept_leaf = input.doc.add_object(dictionary! { "Limits" => vec![Object::string_literal("a"), Object::string_literal("z")], "Names" => vec![Object::string_literal("a"), Object::Reference(kept_file), Object::string_literal("z"), Object::Reference(removed_file)] });
    let tree = input.doc.add_object(dictionary! { "Kids" => vec![Object::Reference(kept_leaf), Object::Reference(removed_leaf)] });
    let root = input
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    input
        .doc
        .get_dictionary_mut(root)
        .unwrap()
        .set("Names", dictionary! { "EmbeddedFiles" => tree });
    let bytes = extract_pages(input, &[1], &limits).unwrap();
    assert!(!bytes.windows(secret.len()).any(|w| w == secret));
    let output = load_document(&bytes, &limits, None, false).unwrap();
    assert_eq!(
        output
            .doc
            .get_dictionary(tree)
            .unwrap()
            .get(b"Kids")
            .unwrap()
            .as_array()
            .unwrap(),
        &[Object::Reference(kept_leaf)]
    );
    let leaf = output.doc.get_dictionary(kept_leaf).unwrap();
    assert_eq!(leaf.get(b"Names").unwrap().as_array().unwrap().len(), 2);
    assert_eq!(
        leaf.get(b"Limits").unwrap().as_array().unwrap(),
        &[Object::string_literal("a"), Object::string_literal("a")]
    );
    for object in output.doc.objects.values() {
        if let Object::Stream(stream) = object {
            let data = stream
                .decompressed_content()
                .unwrap_or_else(|_| stream.content.clone());
            assert!(!data.windows(secret.len()).any(|w| w == secret));
        }
    }
}
