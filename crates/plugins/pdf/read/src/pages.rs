use lopdf::{Object, ObjectId};
use noko_plugin_pdf_core::{
    ErrorKind, Limits, PdfError,
    load::{LoadedDocument, page_ids},
};
use serde::Serialize;
use std::collections::HashSet;
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PageGeometry {
    pub page: u32,
    pub media_box: [f64; 4],
    pub crop_box: [f64; 4],
    pub width: f64,
    pub height: f64,
    pub rotate: i64,
}
fn inherited<'a>(
    doc: &'a lopdf::Document,
    id: ObjectId,
    key: &[u8],
) -> Result<Option<&'a Object>, PdfError> {
    let mut current = id;
    let mut seen = HashSet::new();
    for _ in 0..=64 {
        if !seen.insert(current) {
            return Err(PdfError::new(ErrorKind::InvalidPdf, "page parent cycle"));
        }
        let dict = doc
            .get_object(current)
            .and_then(Object::as_dict)
            .map_err(PdfError::from)?;
        if let Ok(value) = dict.get(key) {
            return doc
                .dereference(value)
                .map(|(_, o)| Some(o))
                .map_err(PdfError::from);
        }
        match dict.get(b"Parent").and_then(Object::as_reference) {
            Ok(parent) => current = parent,
            Err(_) => return Ok(None),
        }
    }
    Err(PdfError::new(
        ErrorKind::InvalidPdf,
        "page parent depth exceeded",
    ))
}
fn rect(obj: &Object) -> Result<[f64; 4], PdfError> {
    let arr = obj.as_array().map_err(PdfError::from)?;
    if arr.len() != 4 {
        return Err(PdfError::new(ErrorKind::InvalidPdf, "invalid page box"));
    }
    let mut result = [0.; 4];
    for (target, value) in result.iter_mut().zip(arr) {
        *target = match value {
            Object::Integer(n) => *n as f64,
            Object::Real(n) => f64::from(*n),
            _ => return Err(PdfError::new(ErrorKind::InvalidPdf, "invalid page box")),
        };
    }
    Ok(result)
}
pub fn page_geometry(
    doc: &LoadedDocument,
    _limits: &Limits,
) -> Result<Vec<PageGeometry>, PdfError> {
    let mut out = Vec::new();
    for (index, id) in page_ids(doc).into_iter().enumerate() {
        let media = rect(
            inherited(&doc.doc, id, b"MediaBox")?
                .ok_or_else(|| PdfError::new(ErrorKind::InvalidPdf, "missing media box"))?,
        )?;
        let crop = inherited(&doc.doc, id, b"CropBox")?
            .map(rect)
            .transpose()?
            .unwrap_or(media);
        let rotate = inherited(&doc.doc, id, b"Rotate")?
            .map(Object::as_i64)
            .transpose()
            .map_err(PdfError::from)?
            .unwrap_or(0)
            .rem_euclid(360);
        let (mut width, mut height) = ((crop[2] - crop[0]).abs(), (crop[3] - crop[1]).abs());
        if rotate == 90 || rotate == 270 {
            std::mem::swap(&mut width, &mut height);
        }
        out.push(PageGeometry {
            page: (index + 1) as u32,
            media_box: media,
            crop_box: crop,
            width,
            height,
            rotate,
        });
    }
    Ok(out)
}
