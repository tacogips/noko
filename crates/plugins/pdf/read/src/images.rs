use crate::embedded::ExtractedBlob;
use noko_plugin_pdf_core::{
    ErrorKind, Limits, PdfError,
    load::{Budget, LoadedDocument, decode_stream_limited, page_ids},
    names::dedupe_names,
};
use serde::Serialize;
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ImageInfo {
    pub page: u32,
    pub object_id: (u32, u16),
    pub width: i64,
    pub height: i64,
    pub bits_per_component: Option<i64>,
    pub color_space: Option<String>,
    pub filters: Vec<String>,
    pub encoded_bytes: usize,
}
pub fn list_images(doc: &LoadedDocument, pages: &[u32]) -> Result<Vec<ImageInfo>, PdfError> {
    let ids = page_ids(doc);
    let mut out = Vec::new();
    for &page in pages {
        let id = *ids
            .get(page.checked_sub(1).unwrap_or(u32::MAX) as usize)
            .ok_or_else(|| PdfError::new(ErrorKind::Usage, "invalid page"))?;
        for image in doc.doc.get_page_images(id).map_err(PdfError::from)? {
            out.push(ImageInfo {
                page,
                object_id: image.id,
                width: image.width,
                height: image.height,
                bits_per_component: image.bits_per_component,
                color_space: image.color_space,
                filters: image.filters.unwrap_or_default(),
                encoded_bytes: image.content.len(),
            });
        }
    }
    Ok(out)
}
pub fn extract_images(
    doc: &LoadedDocument,
    pages: &[u32],
    limits: &Limits,
    budget: &mut Budget,
) -> Result<Vec<ExtractedBlob>, PdfError> {
    let infos = list_images(doc, pages)?;
    let mut out = Vec::new();
    for (index, image) in infos.iter().enumerate() {
        let stream = doc
            .doc
            .get_object(image.object_id)
            .and_then(lopdf::Object::as_stream)
            .map_err(PdfError::from)?;
        let ext = if image.filters.iter().any(|f| f == "DCTDecode") {
            "jpg"
        } else if image.filters.iter().any(|f| f == "JPXDecode") {
            "jp2"
        } else {
            "bin"
        };
        if ext != "bin"
            && image.filters.last().map(String::as_str)
                != Some(if ext == "jpg" {
                    "DCTDecode"
                } else {
                    "JPXDecode"
                })
        {
            return Err(PdfError::new(
                ErrorKind::Unsupported,
                "image codec must be the final filter",
            ));
        }
        let expected_count = if ext == "bin" { 2 } else { 1 };
        if out.len().saturating_add(expected_count) as u64 > limits.max_extracted_files {
            return Err(PdfError::new(
                ErrorKind::LimitExceeded,
                "too many extracted files",
            ));
        }
        let encoded_codec = image.filters.last().is_some_and(|filter| {
            !matches!(
                filter.as_str(),
                "FlateDecode"
                    | "BrotliDecode"
                    | "LZWDecode"
                    | "ASCII85Decode"
                    | "ASCIIHexDecode"
                    | "RunLengthDecode"
            )
        });
        let bytes = if !encoded_codec {
            decode_stream_limited(stream, budget)?
        } else if image.filters.len() > 1 {
            if stream.content.len() as u64 > limits.max_stream_bytes {
                return Err(PdfError::new(
                    ErrorKind::LimitExceeded,
                    "image limit exceeded",
                ));
            }
            let mut prefix = stream.clone();
            let filters = image.filters[..image.filters.len() - 1]
                .iter()
                .map(|name| lopdf::Object::Name(name.as_bytes().to_vec()))
                .collect::<Vec<_>>();
            prefix.dict.set("Filter", lopdf::Object::Array(filters));
            if let Ok(lopdf::Object::Array(params)) = prefix.dict.get_mut(b"DecodeParms") {
                params.truncate(image.filters.len() - 1);
            }
            decode_stream_limited(&prefix, budget)?
        } else {
            if stream.content.len() as u64 > budget.remaining
                || stream.content.len() as u64 > limits.max_stream_bytes
                || stream.content.len() as u64 > budget.max_stream_bytes
            {
                return Err(PdfError::new(
                    ErrorKind::LimitExceeded,
                    "image limit exceeded",
                ));
            }
            budget.remaining -= stream.content.len() as u64;
            stream.content.clone()
        };
        let existing: u64 = out
            .iter()
            .map(|blob: &ExtractedBlob| blob.bytes.len() as u64)
            .sum();
        if existing.saturating_add(bytes.len() as u64) > limits.max_output_bytes {
            return Err(PdfError::new(
                ErrorKind::LimitExceeded,
                "image output limit exceeded",
            ));
        }
        let base = format!("p{}-o{}", image.page, image.object_id.0);
        out.push(ExtractedBlob {
            file_name: format!("{base}.{ext}"),
            bytes,
            source_index: index,
        });
        if ext == "bin" {
            let bytes = serde_json::to_vec(image).map_err(|_| {
                PdfError::new(ErrorKind::Internal, "image metadata serialization failed")
            })?;
            let used: u64 = out.iter().map(|blob| blob.bytes.len() as u64).sum();
            if used.saturating_add(bytes.len() as u64) > limits.max_output_bytes {
                return Err(PdfError::new(
                    ErrorKind::LimitExceeded,
                    "image output limit exceeded",
                ));
            }
            out.push(ExtractedBlob {
                file_name: format!("{base}.json"),
                bytes,
                source_index: index,
            });
        }
        if out.len() as u64 > limits.max_extracted_files {
            return Err(PdfError::new(
                ErrorKind::LimitExceeded,
                "too many extracted files",
            ));
        }
    }
    let names = dedupe_names(
        &out.iter()
            .map(|blob| blob.file_name.clone())
            .collect::<Vec<_>>(),
    );
    for (blob, name) in out.iter_mut().zip(names) {
        blob.file_name = name;
    }
    Ok(out)
}
