#![forbid(unsafe_code)]

pub mod models;
pub mod oauth;
pub mod store;

/// Maximum permitted response size in bytes.
pub const RESPONSE_LIMIT: usize = 64 * 1024 * 1024;

/// Source selected for a credential, in descending precedence order.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CredentialSource {
    AccessToken,
    TokenStoreJson,
    SavedFile,
}

/// Select an available credential without reading process environment.
#[must_use]
pub const fn credential_source(access: bool, json: bool, file: bool) -> Option<CredentialSource> {
    if access {
        Some(CredentialSource::AccessToken)
    } else if json {
        Some(CredentialSource::TokenStoreJson)
    } else if file {
        Some(CredentialSource::SavedFile)
    } else {
        None
    }
}

/// Decode a legacy numeric Apple reference-date timestamp.
#[must_use]
pub fn legacy_reference_date(seconds: f64) -> Option<chrono::DateTime<chrono::Utc>> {
    if !seconds.is_finite() {
        return None;
    }
    let unix = seconds + 978_307_200.0;
    let whole = unix.floor();
    if whole < i64::MIN as f64 || whole >= i64::MAX as f64 {
        return None;
    }
    let nanos = ((unix - whole) * 1_000_000_000.0).round() as u32;
    if nanos == 1_000_000_000 {
        chrono::DateTime::from_timestamp((whole as i64).checked_add(1)?, 0)
    } else {
        chrono::DateTime::from_timestamp(whole as i64, nanos)
    }
}

/// Encode a credential timestamp in UTC ISO-8601 form.
#[must_use]
pub fn format_timestamp(value: chrono::DateTime<chrono::Utc>) -> String {
    value.to_rfc3339_opts(chrono::SecondsFormat::AutoSi, true)
}

/// Data API client with redirects disabled and bounded response bodies.
pub struct YouTubeTransport(noko_httpx::HttpxClient);

impl Default for YouTubeTransport {
    fn default() -> Self {
        Self(noko_httpx::HttpxClient::new(noko_httpx::ClientOptions {
            redirect: noko_httpx::RedirectPolicy::RefuseRedirects,
            ..Default::default()
        }))
    }
}

impl YouTubeTransport {
    /// Send one request and read at most 64 MiB of its response.
    pub async fn execute(
        &self,
        request: http::Request<bytes::Bytes>,
        cancel: &tokio_util::sync::CancellationToken,
    ) -> Result<(http::StatusCode, Vec<u8>), noko_httpx::HttpxError> {
        let (status, _, body) = self.execute_with_headers(request, cancel).await?;
        Ok((status, body))
    }

    /// Send one request and return its headers and bounded response body.
    pub async fn execute_with_headers(
        &self,
        request: http::Request<bytes::Bytes>,
        cancel: &tokio_util::sync::CancellationToken,
    ) -> Result<(http::StatusCode, http::HeaderMap, Vec<u8>), noko_httpx::HttpxError> {
        use noko_httpx::HttpDoer;
        let response = self.0.execute(request, cancel).await?;
        let status = response.status();
        let headers = response.headers().clone();
        let body = noko_httpx::read_body(response, RESPONSE_LIMIT as u64).await?;
        Ok((status, headers, body))
    }
}

/// OAuth scope granted to a YouTube credential.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum YouTubeScope {
    Readonly,
    ForceSsl,
}

impl YouTubeScope {
    /// Whether this scope permits mutations.
    #[must_use]
    pub const fn permits_write(self) -> bool {
        matches!(self, Self::ForceSsl)
    }
}

/// Parse an ASCII decimal timeout in the inclusive range 1 to 600 seconds.
pub fn parse_timeout(input: &str) -> Result<f64, &'static str> {
    if input.is_empty()
        || !input.bytes().all(|b| b.is_ascii_digit() || b == b'.')
        || input.bytes().filter(|b| *b == b'.').count() > 1
        || !input.bytes().any(|b| b.is_ascii_digit())
    {
        return Err("timeout must be a decimal number between 1 and 600");
    }
    let value: f64 = input.parse().map_err(|_| "invalid timeout")?;
    if !value.is_finite() || !(1.0..=600.0).contains(&value) {
        return Err("timeout must be between 1 and 600");
    }
    Ok(value)
}

/// Remove known secret values from a provider reason; public identifiers are not secrets.
#[must_use]
pub fn scrub_reason(reason: &str, secrets: &[&str]) -> String {
    secrets
        .iter()
        .filter(|s| !s.is_empty())
        .fold(reason.to_owned(), |text, secret| {
            text.replace(secret, "[REDACTED]")
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timeout_rejects_non_decimal_and_out_of_range() {
        for value in ["0x1p4", "NaN", "inf", "0", "600.1", "-1", "1e2", "."] {
            assert!(parse_timeout(value).is_err(), "{value}");
        }
        assert_eq!(parse_timeout("1"), Ok(1.0));
        assert_eq!(parse_timeout("600.0"), Ok(600.0));
    }

    #[test]
    fn scrub_preserves_public_identifier() {
        assert_eq!(
            scrub_reason("client-id secret token", &["secret", "token"]),
            "client-id [REDACTED] [REDACTED]"
        );
    }

    #[test]
    fn credential_precedence_and_legacy_dates() {
        assert_eq!(
            credential_source(true, true, true),
            Some(CredentialSource::AccessToken)
        );
        assert_eq!(
            credential_source(false, true, true),
            Some(CredentialSource::TokenStoreJson)
        );
        assert_eq!(
            format_timestamp(legacy_reference_date(0.0).unwrap()),
            "2001-01-01T00:00:00Z"
        );
        assert!(legacy_reference_date(f64::NAN).is_none());
    }
}
