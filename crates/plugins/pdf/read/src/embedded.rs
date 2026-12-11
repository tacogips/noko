use lopdf::{Object, ObjectId};
use noko_plugin_pdf_core::{
    ErrorKind, Limits, PdfError,
    load::{Budget, LoadedDocument, decode_stream_limited, page_ids},
    names::{dedupe_names, sanitize_embedded_name},
};
use serde::Serialize;
use std::collections::HashSet;
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AttachmentInfo {
    pub index: usize,
    pub name: String,
    pub sanitized_name: String,
    pub size: usize,
    pub subtype: Option<String>,
    pub filters: Vec<String>,
    pub source: String,
}
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ExtractedBlob {
    pub file_name: String,
    pub bytes: Vec<u8>,
    pub source_index: usize,
}
struct Entry {
    info: AttachmentInfo,
    stream: ObjectId,
}
fn invalid() -> PdfError {
    PdfError::new(ErrorKind::InvalidPdf, "invalid embedded file structure")
}
fn deref<'a>(doc: &'a lopdf::Document, object: &'a Object) -> Result<&'a Object, PdfError> {
    doc.dereference(object)
        .map(|(_, obj)| obj)
        .map_err(PdfError::from)
}
fn add(
    doc: &lopdf::Document,
    obj: &Object,
    suggested: Option<&Object>,
    source: &str,
    entries: &mut Vec<Entry>,
) -> Result<(), PdfError> {
    let spec = deref(doc, obj)?.as_dict().map_err(PdfError::from)?;
    let name = spec
        .get(b"UF")
        .or_else(|_| spec.get(b"F"))
        .ok()
        .or(suggested)
        .and_then(|o| lopdf::decode_text_string(o).ok())
        .unwrap_or_else(|| "attachment".to_owned());
    let ef = deref(doc, spec.get(b"EF").map_err(PdfError::from)?)?
        .as_dict()
        .map_err(PdfError::from)?;
    let id = ef
        .get(b"UF")
        .or_else(|_| ef.get(b"F"))
        .and_then(Object::as_reference)
        .map_err(PdfError::from)?;
    let stream = doc
        .get_object(id)
        .and_then(Object::as_stream)
        .map_err(PdfError::from)?;
    let filters = stream
        .filters()
        .unwrap_or_default()
        .into_iter()
        .map(|value| String::from_utf8_lossy(value).into_owned())
        .collect();
    let subtype = stream
        .dict
        .get(b"Subtype")
        .ok()
        .and_then(|o| o.as_name().ok())
        .map(|n| String::from_utf8_lossy(n).into_owned());
    let index = entries.len();
    entries.push(Entry {
        info: AttachmentInfo {
            index,
            sanitized_name: sanitize_embedded_name(&name, index),
            name,
            size: stream.content.len(),
            subtype,
            filters,
            source: source.to_owned(),
        },
        stream: id,
    });
    Ok(())
}
fn gather(doc: &LoadedDocument, limits: &Limits) -> Result<Vec<Entry>, PdfError> {
    let d = &doc.doc;
    let mut entries = Vec::new();
    let mut visited = HashSet::new();
    if let Ok(tree) = d
        .catalog()
        .and_then(|c| c.get(b"Names"))
        .and_then(|o| d.dereference(o).map(|(_, o)| o))
        .and_then(Object::as_dict)
        .and_then(|n| n.get(b"EmbeddedFiles"))
    {
        let mut stack = vec![(tree, 0_u8)];
        while let Some((node, depth)) = stack.pop() {
            if entries.len() as u64 > limits.max_objects
                || visited.len() as u64 > limits.max_objects
            {
                return Err(PdfError::new(
                    ErrorKind::LimitExceeded,
                    "attachment structure limit exceeded",
                ));
            }
            if depth > 64 {
                return Err(invalid());
            }
            if let Ok(id) = node.as_reference()
                && !visited.insert(id)
            {
                return Err(invalid());
            }
            let dict = deref(d, node)?.as_dict().map_err(PdfError::from)?;
            if let Ok(names) = dict.get(b"Names") {
                let names = deref(d, names)?.as_array().map_err(PdfError::from)?;
                if names.len() % 2 != 0 {
                    return Err(invalid());
                }
                for pair in names.as_chunks::<2>().0 {
                    if entries.len() as u64 >= limits.max_objects {
                        return Err(PdfError::new(
                            ErrorKind::LimitExceeded,
                            "attachment structure limit exceeded",
                        ));
                    }
                    add(d, &pair[1], Some(&pair[0]), "nameTree", &mut entries)?;
                }
            }
            if let Ok(kids) = dict.get(b"Kids") {
                for kid in deref(d, kids)?
                    .as_array()
                    .map_err(PdfError::from)?
                    .iter()
                    .rev()
                {
                    stack.push((kid, depth + 1));
                }
            }
        }
    }
    for id in page_ids(doc) {
        let page = d
            .get_object(id)
            .and_then(Object::as_dict)
            .map_err(PdfError::from)?;
        if let Ok(annots) = page.get(b"Annots") {
            for annotation in deref(d, annots)?.as_array().map_err(PdfError::from)? {
                let dict = deref(d, annotation)?.as_dict().map_err(PdfError::from)?;
                if dict.get(b"Subtype").and_then(Object::as_name).ok() == Some(b"FileAttachment") {
                    if entries.len() as u64 >= limits.max_objects {
                        return Err(PdfError::new(
                            ErrorKind::LimitExceeded,
                            "attachment structure limit exceeded",
                        ));
                    }
                    add(
                        d,
                        dict.get(b"FS").map_err(PdfError::from)?,
                        None,
                        "annotation",
                        &mut entries,
                    )?;
                }
            }
        }
    }
    Ok(entries)
}
pub fn list_attachments(
    doc: &LoadedDocument,
    _limits: &Limits,
) -> Result<Vec<AttachmentInfo>, PdfError> {
    Ok(gather(doc, _limits)?.into_iter().map(|e| e.info).collect())
}
pub fn extract_attachments(
    doc: &LoadedDocument,
    limits: &Limits,
    budget: &mut Budget,
) -> Result<Vec<ExtractedBlob>, PdfError> {
    let entries = gather(doc, limits)?;
    if entries.len() as u64 > limits.max_extracted_files {
        return Err(PdfError::new(
            ErrorKind::LimitExceeded,
            "too many extracted files",
        ));
    }
    let names = dedupe_names(
        &entries
            .iter()
            .map(|e| e.info.sanitized_name.clone())
            .collect::<Vec<_>>(),
    );
    let mut total = 0_u64;
    entries
        .into_iter()
        .zip(names)
        .map(|(entry, file_name)| {
            let stream = doc
                .doc
                .get_object(entry.stream)
                .and_then(Object::as_stream)
                .map_err(PdfError::from)?;
            let bytes = decode_stream_limited(stream, budget)?;
            total = total.saturating_add(bytes.len() as u64);
            if total > limits.max_output_bytes {
                return Err(PdfError::new(
                    ErrorKind::LimitExceeded,
                    "attachment output limit exceeded",
                ));
            }
            Ok(ExtractedBlob {
                file_name,
                bytes,
                source_index: entry.info.index,
            })
        })
        .collect()
}
