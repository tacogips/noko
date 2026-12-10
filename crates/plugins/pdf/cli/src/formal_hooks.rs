//! Feature-gated access to existing CLI behavior for differential verification.

use crate::Context;
use noko_fsafe::Root;
use noko_plugin_pdf_core::{ErrorKind, PdfError};
use serde_json::Value;

/// Encode a worker payload.
pub fn encode(data: &[u8]) -> String {
    crate::worker::encode(data)
}

/// Decode a canonical worker payload.
pub fn decode(data: &str) -> Result<Vec<u8>, PdfError> {
    crate::worker::decode(data)
}

/// Map a worker error name to its error kind.
pub fn error_kind(name: &str) -> Option<ErrorKind> {
    crate::worker::error_kind(name)
}

/// Resolve a path to its containing root and leaf.
pub fn root_leaf(ctx: &Context, path: &str) -> Result<(Root, String), PdfError> {
    crate::io::root_leaf(ctx, path)
}

/// Redact password fields using the workflow implementation.
pub fn redact_passwords(value: &mut Value) -> Result<(), noko_redact::RedactionFailure> {
    crate::workflow::redact_passwords(value)
}
