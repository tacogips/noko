//! Fixed, bounded Gmail profile read matching the offline wire contract.

use http::{HeaderMap, StatusCode};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use crate::client::{GmailHttpClient, GmailHttpError};

/// The only admitted profile projection for this port.
pub const PROFILE_URL: &str =
    "https://gmail.googleapis.com/gmail/v1/users/me/profile?fields=messagesTotal";
/// Maximum response size for the fixed projection.
pub const PROFILE_RESPONSE_LIMIT: u64 = 4096;

/// Failure to retrieve or decode the fixed profile projection.
#[derive(Debug, thiserror::Error)]
pub enum ProfileError {
    #[error("Gmail profile transport failed")]
    Transport(#[from] GmailHttpError),
    #[error("Gmail profile returned an unsuccessful status")]
    Status,
    #[error("invalid Gmail profile response")]
    InvalidResponse,
}

/// Read the authenticated user's message count using explicitly supplied headers.
pub async fn messages_total(
    client: &GmailHttpClient,
    headers: HeaderMap,
    cancel: &CancellationToken,
) -> Result<u64, ProfileError> {
    let response = client
        .bounded_get(PROFILE_URL, headers, PROFILE_RESPONSE_LIMIT, cancel)
        .await?;
    if response.status != StatusCode::OK {
        return Err(ProfileError::Status);
    }
    decode(&response.body)
}

fn decode(body: &[u8]) -> Result<u64, ProfileError> {
    let profile: Value = serde_json::from_slice(body).map_err(|_| ProfileError::InvalidResponse)?;
    profile["messagesTotal"]
        .as_u64()
        .ok_or(ProfileError::InvalidResponse)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_only_unsigned_message_counts() {
        assert_eq!(decode(br#"{"messagesTotal":2}"#).unwrap(), 2);
        for body in [
            &b"{}"[..],
            &b"{\"messagesTotal\":-1}"[..],
            &b"{\"messagesTotal\":\"2\"}"[..],
            &b"not json"[..],
        ] {
            assert!(matches!(decode(body), Err(ProfileError::InvalidResponse)));
        }
    }
}
