//! Feature-gated access to upstream request construction for the formal harness.
use noko_plugin_s3_core::ReadConditions;

/// Construct conditional headers exactly as the upstream backend does.
pub fn conditions(conditions: &ReadConditions) -> Vec<(http::header::HeaderName, String)> {
    crate::UpstreamBackend::conditions(conditions)
}
