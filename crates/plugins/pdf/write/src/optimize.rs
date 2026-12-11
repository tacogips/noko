use crate::{plain, save_bounded};
use noko_plugin_pdf_core::{Limits, PdfError, load::LoadedDocument};
use serde::Serialize;
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OptimizeReport {
    pub bytes_before: u64,
    pub bytes_after: u64,
    pub objects_before: usize,
    pub objects_after: usize,
    pub pruned_objects: usize,
}
pub fn optimize(
    mut doc: LoadedDocument,
    limits: &Limits,
) -> Result<(Vec<u8>, OptimizeReport), PdfError> {
    plain(&doc)?;
    let objects_before = doc.doc.objects.len();
    doc.doc.delete_zero_length_streams();
    doc.doc.prune_objects();
    let objects_after = doc.doc.objects.len();
    doc.doc.renumber_objects();
    doc.doc.compress();
    let bytes = save_bounded(&mut doc.doc, limits)?;
    let report = OptimizeReport {
        bytes_before: doc.input_len,
        bytes_after: bytes.len() as u64,
        objects_before,
        objects_after,
        pruned_objects: objects_before.saturating_sub(objects_after),
    };
    Ok((bytes, report))
}
