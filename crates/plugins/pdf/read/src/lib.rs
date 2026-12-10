//! Filesystem-free PDF read operations.
#![forbid(unsafe_code)]
pub mod embedded;
pub mod images;
pub mod info;
pub mod outline;
pub mod pages;
pub mod text;
pub mod validate;
pub use embedded::{AttachmentInfo, ExtractedBlob, extract_attachments, list_attachments};
pub use images::{ImageInfo, extract_images, list_images};
pub use info::{DocumentInfo, info};
pub use outline::{OutlineItem, outline};
pub use pages::{PageGeometry, page_geometry};
pub use text::{PageText, TextReport, extract_text};
pub use validate::{Finding, ValidationReport, validate_structure};
