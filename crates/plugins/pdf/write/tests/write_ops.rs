use noko_plugin_pdf_core::{
    Limits,
    load::{load_document, page_ids},
    synth,
};
use noko_plugin_pdf_write::{
    MetadataPatch, clear_metadata, delete_pages, extract_pages, merge, optimize, reorder, rotate,
    set_metadata, split_each, split_ranges,
};
fn load(bytes: &[u8]) -> noko_plugin_pdf_core::load::LoadedDocument {
    load_document(bytes, &Limits::default(), None, false).unwrap()
}
fn text(bytes: &[u8], page: u32) -> String {
    let doc = load(bytes);
    let limits = Limits::default();
    let mut budget = noko_plugin_pdf_core::load::Budget::new(&limits);
    noko_plugin_pdf_read::extract_text(&doc, &[page], &limits, &mut budget)
        .unwrap()
        .pages[0]
        .text
        .clone()
}
#[test]
fn merge_and_manipulate() {
    let limits = Limits::default();
    let merged = merge(
        vec![
            load(&synth::simple(1, "one")),
            load(&synth::simple(1, "two")),
            load(&synth::simple(1, "three")),
        ],
        &limits,
    )
    .unwrap();
    assert_eq!(page_ids(&load(&merged)).len(), 3);
    for (i, s) in ["one", "two", "three"].iter().enumerate() {
        assert!(text(&merged, i as u32 + 1).contains(s));
    }
    let extracted = extract_pages(load(&merged), &[3, 1], &limits).unwrap();
    assert!(text(&extracted, 1).contains("three"));
    let deleted = delete_pages(load(&merged), &[2], &limits).unwrap();
    assert!(text(&deleted, 2).contains("three"));
    let ordered = reorder(load(&merged), &[3, 2, 1], &limits).unwrap();
    assert!(text(&ordered, 1).contains("three"));
    let rotated = rotate(load(&merged), &[2], -90, &limits).unwrap();
    let doc = load(&rotated);
    let id = page_ids(&doc)[1];
    assert_eq!(
        doc.doc
            .get_dictionary(id)
            .unwrap()
            .get(b"Rotate")
            .unwrap()
            .as_i64()
            .unwrap(),
        270
    );
    let ranges = split_ranges(load(&merged), vec![vec![1, 2], vec![3]], &limits).unwrap();
    assert_eq!(page_ids(&load(&ranges[0])).len(), 2);
    assert_eq!(split_each(load(&merged), &limits).unwrap().len(), 3);
}
#[test]
fn metadata_and_optimize() {
    let limits = Limits::default();
    let input = synth::with_info_and_xmp();
    let patch = MetadataPatch {
        title: Some("日本語".into()),
        ..Default::default()
    };
    let updated = set_metadata(load(&input), &patch, &limits).unwrap();
    let doc = load(&updated);
    let info = doc
        .doc
        .trailer
        .get(b"Info")
        .unwrap()
        .as_reference()
        .unwrap();
    assert!(
        doc.doc
            .get_dictionary(info)
            .unwrap()
            .get(b"Title")
            .unwrap()
            .as_str()
            .unwrap()
            .starts_with(&[0xfe, 0xff])
    );
    let cleared = clear_metadata(load(&updated), &limits).unwrap();
    let doc = load(&cleared);
    assert!(!doc.doc.trailer.has(b"Info"));
    let root = doc
        .doc
        .trailer
        .get(b"Root")
        .unwrap()
        .as_reference()
        .unwrap();
    assert!(!doc.doc.get_dictionary(root).unwrap().has(b"Metadata"));
    let (output, report) = optimize(load(&input), &limits).unwrap();
    assert_eq!(report.bytes_after, output.len() as u64);
    assert!(output.len() <= input.len());
    load(&output);
}

#[test]
fn deleted_page_content_is_not_retained_by_destinations() {
    use lopdf::{Object, Stream, dictionary};
    let limits = Limits::default();
    let mut input = load(&synth::simple(3, "kept content"));
    let ids = page_ids(&input);
    let unique = b"REMOVED_PAGE_UNIQUE_SECRET";
    let content = input
        .doc
        .add_object(Stream::new(dictionary! {}, unique.to_vec()));
    input
        .doc
        .get_dictionary_mut(ids[0])
        .unwrap()
        .set("Contents", content);
    let dest = vec![Object::Reference(ids[0]), Object::Name(b"Fit".to_vec())];
    let link = input
        .doc
        .add_object(dictionary! { "Type" => "Annot", "Subtype" => "Link", "Dest" => dest.clone() });
    input
        .doc
        .get_dictionary_mut(ids[1])
        .unwrap()
        .set("Annots", vec![Object::Reference(link)]);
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
        .set("OpenAction", dest);
    let before = input.doc.objects.len();
    let result = delete_pages(input, &[1], &limits).unwrap();
    let output = load(&result);
    assert!(output.doc.objects.len() < before);
    assert!(output.doc.objects.values().all(|object| {
        match object {
            Object::Stream(stream) => !stream
                .content
                .windows(unique.len())
                .any(|window| window == unique),
            _ => true,
        }
    }));
    assert!(!output.doc.objects.contains_key(&ids[0]));
    assert!(!output.doc.get_dictionary(root).unwrap().has(b"OpenAction"));
    assert!(!output.doc.get_dictionary(link).unwrap().has(b"Dest"));
}

#[test]
fn metadata_patch_preserves_direct_info_dictionary() {
    use lopdf::{Object, dictionary};
    let mut input = load(&synth::simple(1, "text"));
    input.doc.trailer.set(
        "Info",
        dictionary! { "Author" => Object::string_literal("existing") },
    );
    let output = set_metadata(
        input,
        &MetadataPatch {
            title: Some("new".into()),
            ..Default::default()
        },
        &Limits::default(),
    )
    .unwrap();
    let doc = load(&output);
    let id = doc
        .doc
        .trailer
        .get(b"Info")
        .unwrap()
        .as_reference()
        .unwrap();
    let info = doc.doc.get_dictionary(id).unwrap();
    assert_eq!(info.get(b"Author").unwrap().as_str().unwrap(), b"existing");
    assert_eq!(info.get(b"Title").unwrap().as_str().unwrap(), b"new");
}
