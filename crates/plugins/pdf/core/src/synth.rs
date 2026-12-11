//! Synthetic PDF documents for tests and examples.
use std::{collections::BTreeMap, sync::Arc};

use lopdf::{
    Document, EncryptionState, EncryptionVersion, Object, ObjectId, Permissions, Stream,
    content::{Content, Operation},
    dictionary,
    encryption::crypt_filters::{Aes256CryptFilter, CryptFilter},
};

fn base(pages: u32, text: &str) -> (Document, ObjectId, ObjectId) {
    let mut doc = Document::with_version("1.7");
    let pages_id = doc.new_object_id();
    let font = doc.add_object(
        dictionary! { "Type" => "Font", "Subtype" => "Type1", "BaseFont" => "Helvetica" },
    );
    let resources = doc.add_object(dictionary! { "Font" => dictionary! { "F1" => font } });
    let content = Content {
        operations: vec![
            Operation::new("BT", vec![]),
            Operation::new("Tf", vec!["F1".into(), 12.into()]),
            Operation::new("Td", vec![20.into(), 700.into()]),
            Operation::new("Tj", vec![Object::string_literal(text)]),
            Operation::new("ET", vec![]),
        ],
    };
    let bytes = content.encode().expect("encode synthetic content");
    let mut kids = Vec::new();
    for _ in 0..pages {
        let content_id = doc.add_object(Stream::new(dictionary! {}, bytes.clone()));
        let page = doc.add_object(
            dictionary! { "Type" => "Page", "Parent" => pages_id, "Contents" => content_id },
        );
        kids.push(Object::Reference(page));
    }
    doc.objects.insert(pages_id, Object::Dictionary(dictionary! { "Type" => "Pages", "Kids" => kids, "Count" => i64::from(pages), "Resources" => resources, "MediaBox" => vec![0.into(), 0.into(), 612.into(), 792.into()] }));
    let catalog = doc.add_object(dictionary! { "Type" => "Catalog", "Pages" => pages_id });
    doc.trailer.set("Root", catalog);
    (doc, pages_id, catalog)
}

fn save(mut doc: Document) -> Vec<u8> {
    let mut bytes = Vec::new();
    doc.save_to(&mut bytes).expect("serialize synthetic PDF");
    bytes
}

pub fn simple(pages: u32, text: &str) -> Vec<u8> {
    save(base(pages, text).0)
}
pub fn many_pages(n: u32) -> Vec<u8> {
    simple(n, "page")
}

pub fn with_outline() -> Vec<u8> {
    let (mut doc, _, catalog) = base(1, "outline");
    let first_page = *doc.get_pages().values().next().expect("page exists");
    let root = doc.new_object_id();
    let item = doc.add_object(dictionary! { "Title" => Object::string_literal("Chapter"), "Parent" => root, "Dest" => vec![first_page.into(), Object::Name(b"Fit".to_vec())] });
    doc.objects.insert(
        root,
        Object::Dictionary(
            dictionary! { "Type" => "Outlines", "First" => item, "Last" => item, "Count" => 1 },
        ),
    );
    doc.get_object_mut(catalog)
        .expect("catalog")
        .as_dict_mut()
        .expect("dictionary")
        .set("Outlines", root);
    save(doc)
}

pub fn with_info_and_xmp() -> Vec<u8> {
    let (mut doc, _, catalog) = base(1, "metadata");
    let info = doc.add_object(dictionary! { "Title" => Object::string_literal("Synthetic PDF"), "Author" => Object::string_literal("noko") });
    doc.trailer.set("Info", info);
    let xmp = doc.add_object(Stream::new(
        dictionary! { "Type" => "Metadata", "Subtype" => "XML" },
        b"<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".to_vec(),
    ));
    doc.get_object_mut(catalog)
        .expect("catalog")
        .as_dict_mut()
        .expect("dictionary")
        .set("Metadata", xmp);
    save(doc)
}

pub fn with_attachment(name: &str, bytes: &[u8]) -> Vec<u8> {
    let (mut doc, _, catalog) = base(1, "attachment");
    let embedded = doc.add_object(Stream::new(
        dictionary! { "Type" => "EmbeddedFile" },
        bytes.to_vec(),
    ));
    let file = doc.add_object(dictionary! { "Type" => "Filespec", "F" => Object::string_literal(name), "UF" => Object::string_literal(name), "EF" => dictionary! { "F" => embedded } });
    let names =
        doc.add_object(dictionary! { "Names" => vec![Object::string_literal(name), file.into()] });
    doc.get_object_mut(catalog)
        .expect("catalog")
        .as_dict_mut()
        .expect("dictionary")
        .set("Names", dictionary! { "EmbeddedFiles" => names });
    save(doc)
}

pub fn with_jpeg_image() -> Vec<u8> {
    let (mut doc, pages, _) = base(1, "image");
    let image = doc.add_object(Stream::new(dictionary! { "Type" => "XObject", "Subtype" => "Image", "Width" => 1, "Height" => 1, "ColorSpace" => "DeviceRGB", "BitsPerComponent" => 8, "Filter" => "DCTDecode" }, vec![0xff, 0xd8, 0xff, 0xd9]));
    let resources = doc
        .get_object(pages)
        .expect("pages")
        .as_dict()
        .expect("dictionary")
        .get(b"Resources")
        .expect("resources")
        .as_reference()
        .expect("reference");
    doc.get_object_mut(resources)
        .expect("resources")
        .as_dict_mut()
        .expect("dictionary")
        .set("XObject", dictionary! { "Im1" => image });
    save(doc)
}

pub fn encrypted_aes256(user_password: &str) -> Vec<u8> {
    let (mut doc, _, _) = base(1, "encrypted");
    let filter: Arc<dyn CryptFilter> = Arc::new(Aes256CryptFilter);
    let state = EncryptionState::try_from(EncryptionVersion::V5 {
        encrypt_metadata: true,
        crypt_filters: BTreeMap::from([(b"StdCF".to_vec(), filter)]),
        file_encryption_key: &[42; 32],
        stream_filter: b"StdCF".to_vec(),
        string_filter: b"StdCF".to_vec(),
        owner_password: "synthetic-owner",
        user_password,
        permissions: Permissions::all(),
    })
    .expect("create encryption state");
    doc.encrypt(&state).expect("encrypt synthetic PDF");
    save(doc)
}

pub fn truncated_xref() -> Vec<u8> {
    let mut bytes = simple(1, "truncated");
    if let Some(pos) = bytes.windows(9).rposition(|window| window == b"startxref") {
        bytes.truncate(pos);
    }
    bytes
}

pub fn pages_cycle() -> Vec<u8> {
    let (mut doc, pages, _) = base(1, "cycle");
    doc.get_object_mut(pages)
        .expect("pages")
        .as_dict_mut()
        .expect("dictionary")
        .set("Kids", vec![Object::Reference(pages)]);
    save(doc)
}

pub fn self_referencing_object_chain() -> Vec<u8> {
    let (mut doc, _, catalog) = base(1, "reference");
    let id = doc.new_object_id();
    doc.objects.insert(id, Object::Reference(id));
    doc.get_object_mut(catalog)
        .expect("catalog")
        .as_dict_mut()
        .expect("dictionary")
        .set("SyntheticChain", id);
    save(doc)
}

pub fn deep_nesting(depth: usize) -> Vec<u8> {
    let (mut doc, pages, _) = base(1, "nested");
    let original_kids = doc
        .get_object(pages)
        .expect("pages")
        .as_dict()
        .expect("dictionary")
        .get(b"Kids")
        .expect("kids")
        .clone();
    let mut child = original_kids;
    for _ in 0..depth {
        let id = doc.add_object(dictionary! { "Type" => "Pages", "Kids" => child, "Count" => 1 });
        child = Object::Array(vec![Object::Reference(id)]);
    }
    doc.get_object_mut(pages)
        .expect("pages")
        .as_dict_mut()
        .expect("dictionary")
        .set("Kids", child);
    save(doc)
}

pub fn flate_bomb(decoded_len: usize) -> Vec<u8> {
    let (mut doc, _, _) = base(1, "bomb");
    let mut stream = Stream::new(dictionary! {}, vec![0; decoded_len]);
    stream.compress().expect("compress synthetic stream");
    let content = doc.add_object(stream);
    let page = *doc.get_pages().values().next().expect("page exists");
    doc.get_object_mut(page)
        .expect("page")
        .as_dict_mut()
        .expect("dictionary")
        .set("Contents", content);
    save(doc)
}

pub fn huge_declared_count() -> Vec<u8> {
    let (mut doc, pages, _) = base(1, "count");
    doc.get_object_mut(pages)
        .expect("pages")
        .as_dict_mut()
        .expect("dictionary")
        .set("Count", 1_i64 << 31);
    save(doc)
}
