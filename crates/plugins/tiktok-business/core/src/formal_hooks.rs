//! Narrow access to production decisions for differential verification.
use crate::{http, redact::Redactor, retry::Class};
use noko_httpx::HttpxError;
use serde_json::Value;

pub fn classify_transport(error: &HttpxError) -> (Class, bool) {
    http::classify_transport(error)
}

pub fn decode_envelope(status: u16, value: Value) -> bool {
    http::decode_envelope(status, value, &Redactor::default()).is_ok()
}
