#![forbid(unsafe_code)]

use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_plugin_gocr_core::{OcrCapability, classify};
use serde_json::Value;

/// Check the method before loading credentials or making a request.
#[must_use]
pub fn allows(http_method: &str, method_id: &str) -> bool {
    classify(http_method, method_id) == OcrCapability::Writer
}

#[derive(Debug, PartialEq, Eq)]
pub enum DocumentBodyError {
    InvalidObject,
    DocumentAlreadyPresent,
}

/// Insert an inline raw document without reserializing existing fields.
pub fn document_body(
    body: &str,
    bytes: &[u8],
    mime_type: &str,
) -> Result<String, DocumentBodyError> {
    let value: Value = serde_json::from_str(body).map_err(|_| DocumentBodyError::InvalidObject)?;
    let object = value.as_object().ok_or(DocumentBodyError::InvalidObject)?;
    if ["rawDocument", "inlineDocument", "gcsDocument"]
        .iter()
        .any(|key| object.contains_key(*key))
    {
        return Err(DocumentBodyError::DocumentAlreadyPresent);
    }
    let close = body.rfind('}').ok_or(DocumentBodyError::InvalidObject)?;
    let raw = serde_json::json!({"content": STANDARD.encode(bytes), "mimeType": mime_type});
    let comma = if object.is_empty() { "" } else { "," };
    let mut result = String::with_capacity(body.len() + bytes.len() * 2);
    result.push_str(&body[..close]);
    result.push_str(comma);
    result.push_str("\"rawDocument\":");
    result.push_str(&raw.to_string());
    result.push_str(&body[close..]);
    Ok(result)
}

/// Execute one writer request; callers must also check `allows` before credential loading.
pub async fn execute(
    transport: &noko_plugin_gocr_core::OcrTransport,
    method_id: &str,
    request: http::Request<bytes::Bytes>,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<(http::StatusCode, Vec<u8>), Value> {
    if !allows(request.method().as_str(), method_id) {
        return Err(noko_plugin_gocr_core::error_envelope(
            OcrCapability::Writer,
            false,
            "Capability denied",
        ));
    }
    match transport.execute(request, cancel).await {
        Ok((status, _)) if status.is_server_error() => Err(noko_plugin_gocr_core::error_envelope(
            OcrCapability::Writer,
            true,
            "Server error",
        )),
        Ok(response) => Ok(response),
        Err(_) => Err(noko_plugin_gocr_core::error_envelope(
            OcrCapability::Writer,
            true,
            "Transport error",
        )),
    }
}

/// Submit once and poll the returned operation with the reader-only poller.
pub fn call_and_wait<E>(
    clock: &mut impl noko_plugin_gocr_read::PollClock,
    deadline: std::time::Duration,
    interval: std::time::Duration,
    submit: impl FnOnce() -> Result<Value, E>,
    fetch: impl FnMut(&str, std::time::Duration) -> Result<Value, E>,
) -> Result<Value, noko_plugin_gocr_read::ReadError<E>> {
    let operation = submit().map_err(noko_plugin_gocr_read::ReadError::Request)?;
    let name = operation
        .get("name")
        .and_then(Value::as_str)
        .filter(|name| !name.is_empty())
        .ok_or(noko_plugin_gocr_read::ReadError::InvalidResponse)?;
    noko_plugin_gocr_read::wait_for_operation(clock, name, deadline, interval, fetch)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn refuses_existing_documents_and_denies_delete() {
        for field in ["rawDocument", "inlineDocument", "gcsDocument"] {
            let input = format!("{{\"{field}\":null}}");
            assert_eq!(
                document_body(&input, b"x", "text/plain"),
                Err(DocumentBodyError::DocumentAlreadyPresent)
            );
        }
        assert!(!allows("DELETE", "delete"));
        assert!(!allows("POST", "x.batchDeleteDocuments"));
        assert!(allows("POST", "x.process"));
    }

    #[test]
    fn splice_preserves_existing_text_and_escapes_new_values() {
        let body = " { \"field\" : [1,2] } \n";
        let result = document_body(body, b"a", "text/\"plain").expect("valid object");
        assert!(result.starts_with(" { \"field\" : [1,2] ,"));
        assert!(result.ends_with("} \n"));
        let value: Value = serde_json::from_str(&result).expect("valid output");
        assert_eq!(
            value["rawDocument"],
            json!({"content":"YQ==", "mimeType":"text/\"plain"})
        );
    }
}
