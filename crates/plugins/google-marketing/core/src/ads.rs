//! Google Ads single-shot transport for mutations.
use bytes::Bytes;
use noko_google_auth::SecretString;
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

/// Transport failure without credential or response-body details.
#[derive(Debug, thiserror::Error)]
pub enum AdsError {
    #[error("invalid Google Ads request")]
    InvalidRequest,
    #[error("Google Ads request failed")]
    Transport,
    #[error("Google Ads returned HTTP {0}")]
    Status(u16),
    #[error("invalid Google Ads response")]
    InvalidResponse,
}

/// An injectable, single-attempt Google Ads request sender.
pub trait AdsTransport: Send + Sync {
    fn post<'a>(
        &'a self,
        customer: &'a str,
        method: &'a str,
        body: serde_json::Value,
    ) -> Pin<Box<dyn Future<Output = Result<serde_json::Value, AdsError>> + Send + 'a>>;
}

/// Google Ads HTTP transport with fixed provider origin and credentials.
pub struct AdsHttpTransport {
    client: noko_httpx::HttpxClient,
    access_token: SecretString,
    developer_token: SecretString,
    cancel: CancellationToken,
    #[cfg(test)]
    loopback_addr: Option<std::net::SocketAddr>,
}
impl AdsHttpTransport {
    #[must_use]
    pub fn new(
        access_token: SecretString,
        developer_token: SecretString,
        cancel: CancellationToken,
    ) -> Self {
        Self {
            client: crate::http::single_shot_client(),
            access_token,
            developer_token,
            cancel,
            #[cfg(test)]
            loopback_addr: None,
        }
    }
}
impl AdsTransport for AdsHttpTransport {
    fn post<'a>(
        &'a self,
        customer: &'a str,
        method: &'a str,
        body: serde_json::Value,
    ) -> Pin<Box<dyn Future<Output = Result<serde_json::Value, AdsError>> + Send + 'a>> {
        Box::pin(async move {
            if customer.is_empty()
                || !customer.bytes().all(|b| b.is_ascii_digit())
                || method.is_empty()
                || !method
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b':')
                || self.access_token.is_empty()
                || self.developer_token.is_empty()
            {
                return Err(AdsError::InvalidRequest);
            }
            let separator = if method.starts_with(':') { "" } else { "/" };
            let url = format!(
                "https://googleads.googleapis.com/v25/customers/{customer}{separator}{method}"
            );
            #[cfg(test)]
            let url = match self.loopback_addr {
                Some(addr) if addr.ip().is_loopback() => {
                    format!("http://{addr}/v25/customers/{customer}{separator}{method}")
                }
                Some(_) => return Err(AdsError::InvalidRequest),
                None => url,
            };
            let mut body = body;
            body.sort_all_objects();
            let payload = serde_json::to_vec(&body).map_err(|_| AdsError::InvalidRequest)?;
            let request = http::Request::post(url)
                .header(
                    http::header::AUTHORIZATION,
                    format!("Bearer {}", self.access_token.expose_secret()),
                )
                .header("developer-token", self.developer_token.expose_secret())
                .header("login-customer-id", customer)
                .header(http::header::CONTENT_TYPE, "application/json")
                .body(Bytes::from(payload))
                .map_err(|_| AdsError::InvalidRequest)?;
            let response =
                crate::http::execute(&self.client, request, &self.cancel, 8 * 1024 * 1024)
                    .await
                    .map_err(|_| AdsError::Transport)?;
            if !response.status.is_success() {
                return Err(AdsError::Status(response.status.as_u16()));
            }
            serde_json::from_slice(&response.body).map_err(|_| AdsError::InvalidResponse)
        })
    }
}

#[cfg(test)]
#[path = "ads_wire_tests.rs"]
mod wire_tests;

#[cfg(test)]
mod json_order_tests {
    use super::*;
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};
    #[tokio::test]
    async fn ads_request_sorts_nested_wire_bytes() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({})))
            .mount(&server)
            .await;
        let mut transport = AdsHttpTransport::new(
            SecretString::new("synthetic"),
            SecretString::new("synthetic"),
            CancellationToken::new(),
        );
        transport.loopback_addr = Some(*server.address());
        let body = serde_json::json!({"z":[{"z":1,"a":2}],"a":3});
        transport
            .post("123", "campaigns:mutate", body)
            .await
            .unwrap();
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests[0].body, br#"{"a":3,"z":[{"a":2,"z":1}]}"#);
    }
}
