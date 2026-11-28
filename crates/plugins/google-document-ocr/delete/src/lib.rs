#![forbid(unsafe_code)]

use noko_plugin_gocr_core::{OcrCapability, classify};

/// Check before credential loading or network access.
#[must_use]
pub fn allows(http_method: &str, method_id: &str) -> bool {
    classify(http_method, method_id) == OcrCapability::Deleter
}

/// Execute one deleter request; callers must check `allows` before credential loading.
pub async fn execute(
    transport: &noko_plugin_gocr_core::OcrTransport,
    method_id: &str,
    request: http::Request<bytes::Bytes>,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<(http::StatusCode, Vec<u8>), serde_json::Value> {
    if !allows(request.method().as_str(), method_id) {
        return Err(noko_plugin_gocr_core::error_envelope(
            OcrCapability::Deleter,
            false,
            "Capability denied",
        ));
    }
    match transport.execute(request, cancel).await {
        Ok((status, _)) if status.is_server_error() => Err(noko_plugin_gocr_core::error_envelope(
            OcrCapability::Deleter,
            true,
            "Server error",
        )),
        Ok(response) => Ok(response),
        Err(_) => Err(noko_plugin_gocr_core::error_envelope(
            OcrCapability::Deleter,
            true,
            "Transport error",
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::allows;

    #[test]
    fn only_deleter_methods_are_allowed() {
        assert!(allows("DELETE", "x.delete"));
        assert!(allows("POST", "x.batchDeleteDocuments"));
        assert!(!allows("GET", "x.list"));
        assert!(!allows("POST", "x.process"));
    }
}
