use noko_plugin_pdf_core::{
    ErrorKind, Limits, PdfError,
    load::{Budget, LoadedDocument, decode_stream_limited, page_ids},
};
use serde::Serialize;
use std::collections::BTreeMap;

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DocumentInfo {
    pub page_count: usize,
    pub version: String,
    pub encrypted: bool,
    pub info: BTreeMap<String, String>,
    pub producer: Option<String>,
    pub creator: Option<String>,
    pub xmp: Option<String>,
    pub xmp_omitted: Option<String>,
    pub xmp_truncated: bool,
}
pub fn info(loaded: &LoadedDocument, limits: &Limits) -> Result<DocumentInfo, PdfError> {
    let doc = &loaded.doc;
    let mut budget = Budget::new(limits);
    for page in page_ids(loaded) {
        let remaining =
            usize::try_from(limits.max_stream_bytes.min(budget.remaining)).unwrap_or(usize::MAX);
        let content = doc
            .get_page_content_with_limit(page, remaining)
            .map_err(PdfError::from)?;
        budget.remaining = budget.remaining.saturating_sub(content.len() as u64);
    }
    let mut values = BTreeMap::new();
    if let Ok(dict) = doc
        .trailer
        .get(b"Info")
        .and_then(|o| doc.dereference(o).map(|(_, o)| o))
        .and_then(lopdf::Object::as_dict)
    {
        for (key, value) in dict.iter() {
            if let Ok(value) = lopdf::decode_text_string(value) {
                values.insert(String::from_utf8_lossy(key).into_owned(), value);
            }
        }
    }
    let mut xmp_truncated = false;
    let mut xmp_omitted = None;
    let xmp = if let Ok(stream) = doc
        .catalog()
        .and_then(|d| d.get(b"Metadata"))
        .and_then(|o| doc.dereference(o).map(|(_, o)| o))
        .and_then(lopdf::Object::as_stream)
    {
        match decode_stream_limited(stream, &mut Budget::new(limits)) {
            Ok(bytes) => {
                let mut text = String::from_utf8_lossy(&bytes).into_owned();
                let max = usize::try_from(limits.max_text_bytes).unwrap_or(usize::MAX);
                if text.len() > max {
                    let mut end = max;
                    while !text.is_char_boundary(end) {
                        end -= 1;
                    }
                    text.truncate(end);
                    xmp_truncated = true;
                }
                Some(text)
            }
            Err(err) if err.kind == ErrorKind::LimitExceeded => {
                xmp_omitted = Some("streamLimitExceeded".to_owned());
                None
            }
            Err(err) => return Err(err),
        }
    } else {
        None
    };
    Ok(DocumentInfo {
        page_count: page_ids(loaded).len(),
        version: doc.version.clone(),
        encrypted: loaded.encrypted,
        producer: values.get("Producer").cloned(),
        creator: values.get("Creator").cloned(),
        info: values,
        xmp,
        xmp_omitted,
        xmp_truncated,
    })
}
