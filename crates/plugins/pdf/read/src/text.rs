use noko_plugin_pdf_core::{
    ErrorKind, Limits, PdfError,
    load::{Budget, LoadedDocument, decode_stream_limited, page_ids},
};
use serde::Serialize;
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PageText {
    pub page: u32,
    pub text: String,
    pub truncated: bool,
    pub error: Option<String>,
    #[serde(skip)]
    pub error_kind: Option<ErrorKind>,
}
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TextReport {
    pub pages: Vec<PageText>,
    pub total_bytes: usize,
    pub truncated: bool,
}
// lopdf decodes a ToUnicode CMap when there is no explicit encoding, or
// when the encoding (including a base encoding) is Identity-H/Identity-V.
fn uses_unicode_map(doc: &lopdf::Document, font: &lopdf::Dictionary) -> bool {
    let Ok(value) = font.get(b"Encoding") else {
        return true;
    };
    let Ok((_, value)) = doc.dereference(value) else {
        return false;
    };
    let encoding = if let Ok(dict) = value.as_dict() {
        dict.get(b"BaseEncoding").ok()
    } else {
        Some(value)
    };
    matches!(
        encoding.and_then(|obj| obj.as_name().ok()),
        Some(b"Identity-H" | b"Identity-V")
    )
}

fn charge_font_maps(
    doc: &LoadedDocument,
    page: lopdf::ObjectId,
    budget: &mut Budget,
) -> Result<(), PdfError> {
    let fonts = doc.doc.get_page_fonts(page).map_err(PdfError::from)?;
    for font in fonts.values() {
        if !uses_unicode_map(&doc.doc, font) {
            continue;
        }
        let Ok(value) = font.get(b"ToUnicode") else {
            continue;
        };
        let Ok((_, object)) = doc.doc.dereference(value) else {
            continue;
        };
        let Ok(stream) = object.as_stream() else {
            continue;
        };
        decode_stream_limited(stream, budget)?;
    }
    Ok(())
}
pub fn extract_text(
    doc: &LoadedDocument,
    pages: &[u32],
    limits: &Limits,
    budget: &mut Budget,
) -> Result<TextReport, PdfError> {
    let mut report = TextReport {
        pages: Vec::new(),
        total_bytes: 0,
        truncated: false,
    };
    let max = usize::try_from(limits.max_text_bytes).unwrap_or(usize::MAX);
    for &page in pages {
        let mut item = PageText {
            page,
            text: String::new(),
            truncated: false,
            error: None,
            error_kind: None,
        };
        let bound =
            usize::try_from(limits.max_stream_bytes.min(budget.remaining)).unwrap_or(usize::MAX);
        let id = page
            .checked_sub(1)
            .and_then(|n| page_ids(doc).get(n as usize).copied());
        let content = id
            .ok_or_else(|| PdfError::new(ErrorKind::InvalidPdf, "invalid page"))
            .and_then(|id| {
                charge_font_maps(doc, id, budget)?;
                let remaining = usize::try_from(limits.max_stream_bytes.min(budget.remaining))
                    .unwrap_or(usize::MAX);
                doc.doc
                    .get_page_content_with_limit(id, remaining)
                    .map_err(PdfError::from)
            });
        match content {
            Ok(bytes) => budget.remaining = budget.remaining.saturating_sub(bytes.len() as u64),
            Err(error) => {
                item.error_kind = Some(error.kind);
                item.error = Some(error.to_string());
                report.pages.push(item);
                continue;
            }
        }
        for chunk in doc.doc.extract_text_chunks_with_limit(&[page], bound) {
            match chunk {
                Ok(chunk) => {
                    let left = max.saturating_sub(report.total_bytes + item.text.len());
                    if chunk.len() > left {
                        let mut end = left;
                        while !chunk.is_char_boundary(end) {
                            end -= 1;
                        }
                        item.text.push_str(&chunk[..end]);
                        item.truncated = true;
                        report.truncated = true;
                        break;
                    }
                    item.text.push_str(&chunk);
                }
                Err(err) => {
                    let error = PdfError::from(err);
                    item.error_kind = Some(error.kind);
                    item.error = Some(error.to_string());
                    break;
                }
            }
        }
        report.total_bytes += item.text.len();
        report.pages.push(item);
        if report.total_bytes >= max {
            report.truncated = true;
            if let Some(last) = report.pages.last_mut() {
                last.truncated = true;
            }
            break;
        }
    }
    Ok(report)
}
