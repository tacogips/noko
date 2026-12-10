//! Filesystem-free PDF manipulation.
#![forbid(unsafe_code)]
pub mod crypt;
pub mod merge;
pub mod metadata;
pub mod optimize;
mod page_prune;
pub mod pages;
pub mod save;
mod structure_prune;
pub use crypt::{Algorithm, EncryptRequest, decrypt, encrypt};
pub use merge::merge;
pub use metadata::{MetadataPatch, clear_metadata, set_metadata};
use noko_plugin_pdf_core::{ErrorKind, PdfError};
pub use optimize::{OptimizeReport, optimize};
pub use pages::{
    PageOutput, delete_pages, delete_pages_with_warnings, extract_pages,
    extract_pages_with_warnings, reorder, rotate, split_each, split_each_with_warnings,
    split_ranges, split_ranges_with_warnings,
};
pub use save::save_bounded;
fn usage() -> PdfError {
    PdfError::new(ErrorKind::Usage, "invalid page selection")
}
fn limit() -> PdfError {
    PdfError::new(ErrorKind::LimitExceeded, "PDF limit exceeded")
}
fn plain(doc: &noko_plugin_pdf_core::load::LoadedDocument) -> Result<(), PdfError> {
    if doc.encrypted {
        Err(PdfError::new(
            ErrorKind::PasswordRequired,
            "encrypted input",
        ))
    } else {
        Ok(())
    }
}
