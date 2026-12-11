use crate::{plain, save_bounded};
use lopdf::{Document, Object, ObjectId, StringFormat, dictionary};
use noko_plugin_pdf_core::{Limits, PdfError, load::LoadedDocument};
use serde::{Deserialize, Serialize};
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MetadataPatch {
    pub title: Option<String>,
    pub author: Option<String>,
    pub subject: Option<String>,
    pub keywords: Option<String>,
    pub creator: Option<String>,
    pub producer: Option<String>,
}
fn pdf_string(s: &str) -> Object {
    if s.is_ascii() {
        Object::string_literal(s)
    } else {
        let mut bytes = vec![0xfe, 0xff];
        for c in s.encode_utf16() {
            bytes.extend(c.to_be_bytes());
        }
        Object::String(bytes, StringFormat::Hexadecimal)
    }
}
pub fn set_metadata(
    mut doc: LoadedDocument,
    fields: &MetadataPatch,
    limits: &Limits,
) -> Result<Vec<u8>, PdfError> {
    plain(&doc)?;
    let id = info_id(&mut doc.doc);
    let info = doc.doc.get_dictionary_mut(id).map_err(PdfError::from)?;
    for (key, value) in [
        ("Title", &fields.title),
        ("Author", &fields.author),
        ("Subject", &fields.subject),
        ("Keywords", &fields.keywords),
        ("Creator", &fields.creator),
        ("Producer", &fields.producer),
    ] {
        if let Some(value) = value {
            info.set(key, pdf_string(value));
        }
    }
    doc.doc.prune_objects();
    save_bounded(&mut doc.doc, limits)
}

pub(crate) fn info_id(doc: &mut Document) -> ObjectId {
    match doc.trailer.get(b"Info").and_then(Object::as_reference) {
        Ok(id) => id,
        Err(_) => {
            let existing = doc
                .trailer
                .get(b"Info")
                .ok()
                .and_then(|info| info.as_dict().ok())
                .cloned()
                .unwrap_or_else(|| dictionary! {});
            let id = doc.add_object(existing);
            doc.trailer.set("Info", id);
            id
        }
    }
}
pub fn clear_metadata(mut doc: LoadedDocument, limits: &Limits) -> Result<Vec<u8>, PdfError> {
    plain(&doc)?;
    doc.doc.trailer.remove(b"Info");
    let root = doc
        .doc
        .trailer
        .get(b"Root")
        .and_then(Object::as_reference)
        .map_err(PdfError::from)?;
    doc.doc
        .get_dictionary_mut(root)
        .map_err(PdfError::from)?
        .remove(b"Metadata");
    doc.doc.prune_objects();
    save_bounded(&mut doc.doc, limits)
}
