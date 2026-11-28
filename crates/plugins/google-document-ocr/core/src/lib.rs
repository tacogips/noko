#![forbid(unsafe_code)]

pub mod discovery;

mod catalog;
mod diagnostic;
mod request;

pub use catalog::{MethodSpec, OcrCapability, catalog, classify, find_method};
pub use diagnostic::{error_envelope, sanitize_diagnostic, success_envelope};
pub use request::{OcrTransport, expand_path, host_for_location};
