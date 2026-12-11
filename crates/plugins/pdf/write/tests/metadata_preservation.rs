use lopdf::{Document, Object, dictionary};
use noko_plugin_pdf_core::{
    Limits,
    load::{LoadedDocument, load_document},
};
use noko_plugin_pdf_write::{
    Algorithm, EncryptRequest, MetadataPatch, decrypt, delete_pages, encrypt, extract_pages, merge,
    optimize, reorder, rotate, set_metadata, split_each, split_ranges,
};

fn fixture(direct: bool) -> LoadedDocument {
    let mut doc = Document::with_version("1.7");
    let pages = doc.new_object_id();
    let mut kids = Vec::new();
    for _ in 0..3 {
        kids.push(Object::Reference(doc.add_object(dictionary! {
            "Type" => "Page", "Parent" => pages, "MediaBox" => vec![0.into(), 0.into(), 100.into(), 100.into()]
        })));
    }
    doc.objects.insert(
        pages,
        Object::Dictionary(dictionary! { "Type" => "Pages", "Count" => 3, "Kids" => kids }),
    );
    let root = doc.add_object(dictionary! { "Type" => "Catalog", "Pages" => pages });
    doc.trailer.set("Root", root);
    let info = dictionary! { "Title" => Object::string_literal("title"), "Author" => Object::string_literal("author"), "Custom" => Object::string_literal("custom"), "ModDate" => Object::string_literal("old") };
    if direct {
        doc.trailer.set("Info", info);
    } else {
        let id = doc.add_object(info);
        doc.trailer.set("Info", id);
    }
    LoadedDocument {
        doc,
        encrypted: false,
        input_len: 0,
    }
}
fn load(bytes: &[u8]) -> LoadedDocument {
    load_document(bytes, &Limits::default(), None, false).unwrap()
}
fn assert_info(doc: &Document) {
    let info = doc.trailer.get(b"Info").unwrap();
    let info = match info {
        Object::Reference(id) => doc.get_dictionary(*id).unwrap(),
        Object::Dictionary(dict) => dict,
        _ => panic!("invalid Info"),
    };
    for (key, expected) in [
        (b"Title".as_slice(), b"title".as_slice()),
        (b"Author", b"author"),
        (b"Custom", b"custom"),
    ] {
        assert_eq!(info.get(key).unwrap().as_str().unwrap(), expected);
    }
}
#[test]
fn producer_preserves_direct_and_indirect_info() {
    for direct in [true, false] {
        let mut input = fixture(direct);
        let bytes =
            noko_plugin_pdf_write::save::save_with_producer(&mut input.doc, &Limits::default())
                .unwrap();
        let output = load(&bytes);
        assert_info(&output.doc);
        let id = output
            .doc
            .trailer
            .get(b"Info")
            .unwrap()
            .as_reference()
            .unwrap();
        let info = output.doc.get_dictionary(id).unwrap();
        assert!(
            info.get(b"Producer")
                .unwrap()
                .as_str()
                .unwrap()
                .starts_with(b"noko-pdf ")
        );
        let date = info.get(b"ModDate").unwrap().as_str().unwrap();
        assert_eq!(date.len(), 17);
        assert!(date.starts_with(b"D:") && date.ends_with(b"Z"));
    }
}
#[test]
fn metadata_survives_write_operations() {
    let limits = Limits::default();
    for direct in [true, false] {
        let results = vec![
            merge(vec![fixture(direct), fixture(false)], &limits).unwrap(),
            extract_pages(fixture(direct), &[1], &limits).unwrap(),
            delete_pages(fixture(direct), &[2], &limits).unwrap(),
            reorder(fixture(direct), &[3, 2, 1], &limits).unwrap(),
            rotate(fixture(direct), &[1], 90, &limits).unwrap(),
            set_metadata(fixture(direct), &MetadataPatch::default(), &limits).unwrap(),
            optimize(fixture(direct), &limits).unwrap().0,
        ];
        for bytes in results
            .into_iter()
            .chain(split_each(fixture(direct), &limits).unwrap())
            .chain(split_ranges(fixture(direct), vec![vec![1, 2], vec![3]], &limits).unwrap())
        {
            assert_info(&load(&bytes).doc);
        }
        let bytes = encrypt(
            fixture(direct),
            EncryptRequest {
                algorithm: Algorithm::Aes128,
                user_password: "pass".into(),
                owner_password: None,
                allow_legacy_rc4: false,
            },
            &limits,
        )
        .unwrap();
        let encrypted = load_document(&bytes, &limits, Some("pass"), false).unwrap();
        assert_info(&encrypted.doc);
        assert_info(&load(&decrypt(encrypted, &limits).unwrap()).doc);
    }
}
