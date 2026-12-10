use noko_plugin_pdf_core::{Limits, PdfError, load::LoadedDocument};
use serde::Serialize;
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OutlineItem {
    pub title: String,
    pub level: usize,
    pub page: Option<u32>,
}
pub fn outline(doc: &LoadedDocument, _limits: &Limits) -> Result<Vec<OutlineItem>, PdfError> {
    if !doc.doc.catalog().map_err(PdfError::from)?.has(b"Outlines") {
        return Ok(Vec::new());
    }
    let toc = doc.doc.get_toc().map_err(PdfError::from)?;
    Ok(toc
        .toc
        .into_iter()
        .map(|item| OutlineItem {
            title: item.title,
            level: item.level,
            page: u32::try_from(item.page).ok().filter(|p| *p != 0),
        })
        .collect())
}
