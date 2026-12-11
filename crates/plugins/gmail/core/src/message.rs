//! A bounded, read-only Gmail message metadata projection.
use crate::client::GmailResponse;
use http::{HeaderMap, StatusCode};
use serde::{Deserialize, Serialize};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

use crate::client::{GmailHttpClient, GmailHttpError};

/// Maximum size of one projected message response.
pub const MESSAGE_RESPONSE_LIMIT: u64 = 64 * 1024;

/// Fields admitted from a Gmail message response.
#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Message {
    pub id: String,
    pub thread_id: String,
    pub snippet: String,
}

#[derive(Debug, thiserror::Error)]
pub enum MessageError {
    #[error("invalid message ID")]
    InvalidId,
    #[error("Gmail message transport failed")]
    Transport(#[from] GmailHttpError),
    #[error("Gmail authentication required")]
    AuthRequired,
    #[error("Gmail message request failed")]
    Status,
    #[error("invalid Gmail message response")]
    InvalidResponse,
    #[error(transparent)]
    Redaction(#[from] noko_redact::RedactionFailure),
}

/// Build the only supported message request, with an explicit field mask.
pub fn message_url(id: &str) -> Result<String, MessageError> {
    if id.is_empty()
        || id.len() > 128
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(MessageError::InvalidId);
    }
    Ok(format!(
        "https://gmail.googleapis.com/gmail/v1/users/me/messages/{id}?format=metadata&fields=id,threadId,snippet"
    ))
}

/// Injectable bounded request transport, used by the reader and offline tests.
pub trait MessageTransport {
    fn get<'a>(
        &'a self,
        url: &'a str,
        headers: HeaderMap,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<GmailResponse, GmailHttpError>> + Send + 'a>>;
}

impl MessageTransport for GmailHttpClient {
    fn get<'a>(
        &'a self,
        url: &'a str,
        headers: HeaderMap,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<GmailResponse, GmailHttpError>> + Send + 'a>> {
        Box::pin(self.bounded_get(url, headers, MESSAGE_RESPONSE_LIMIT, cancel))
    }
}

/// Fetch one message; callers supply the authenticated headers.
pub async fn get(
    client: &impl MessageTransport,
    headers: HeaderMap,
    id: &str,
    cancel: &CancellationToken,
) -> Result<Message, MessageError> {
    let url = message_url(id)?;
    let response = client.get(&url, headers, cancel).await?;
    decode(response.status, &response.body, id)
}

/// Execute the reader's message command using an injected transport and token.
pub async fn run_reader(
    args: &[String],
    token: &str,
    client: &impl MessageTransport,
    cancel: &CancellationToken,
) -> Result<serde_json::Value, MessageError> {
    let [command, operation, flag, id] = args else {
        return Err(MessageError::InvalidId);
    };
    if command != "message" || operation != "get" || flag != "--id" {
        return Err(MessageError::InvalidId);
    }
    message_url(id)?;
    if token.is_empty() {
        return Err(MessageError::AuthRequired);
    }
    let mut value = http::HeaderValue::from_str(&format!("Bearer {token}"))
        .map_err(|_| MessageError::AuthRequired)?;
    value.set_sensitive(true);
    let mut headers = HeaderMap::new();
    headers.insert(http::header::AUTHORIZATION, value);
    let message = get(client, headers, id, cancel).await?;
    Ok(serde_json::json!({"ok": true, "data": message}))
}

pub(crate) fn decode(
    status: StatusCode,
    body: &[u8],
    requested_id: &str,
) -> Result<Message, MessageError> {
    if status == StatusCode::UNAUTHORIZED || status == StatusCode::FORBIDDEN {
        return Err(MessageError::AuthRequired);
    }
    if status != StatusCode::OK {
        return Err(MessageError::Status);
    }
    let message: Message =
        serde_json::from_slice(body).map_err(|_| MessageError::InvalidResponse)?;
    if message.id != requested_id || message.thread_id.is_empty() {
        return Err(MessageError::InvalidResponse);
    }
    Ok(message)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validates_ids_and_filters_response() {
        for id in ["", "../other", "a?fields=all", "a/b"] {
            assert!(message_url(id).is_err());
        }
        let message = decode(StatusCode::OK, br#"{"id":"abc","threadId":"thread","snippet":"synthetic","payload":{"secret":"discard"}}"#, "abc").unwrap();
        assert_eq!(
            serde_json::to_value(message).unwrap(),
            serde_json::json!({"id":"abc","threadId":"thread","snippet":"synthetic"})
        );
        assert!(matches!(
            decode(StatusCode::UNAUTHORIZED, b"{}", "abc"),
            Err(MessageError::AuthRequired)
        ));
        assert!(matches!(
            decode(StatusCode::OK, b"{}", "abc"),
            Err(MessageError::InvalidResponse)
        ));
    }
}
