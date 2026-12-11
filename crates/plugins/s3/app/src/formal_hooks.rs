//! Feature-gated access to production decisions for formal conformance checks.

use noko_plugin_s3_core::BackendError;

/// Return the production HTTP response for a backend error.
pub fn map_error(error: BackendError) -> super::HttpResponse {
    super::map_error(error)
}
