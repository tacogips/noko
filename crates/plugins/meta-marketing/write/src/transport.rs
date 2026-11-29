//! Single-attempt Graph mutation transport.
use bytes::Bytes;
use http::{
    Request,
    header::{AUTHORIZATION, CONTENT_TYPE},
};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy};
use noko_plugin_meta_core::{ApiVersion, GraphPath};
use tokio_util::sync::CancellationToken;

#[derive(Debug, PartialEq, Eq, thiserror::Error)]
#[error("transport failure or invalid request")]
pub struct TransportError;

/// Post once to the pinned Graph origin; callers must journal before invoking.
/// Redirects are never followed and their status is returned for reconciliation.
pub async fn post_once(
    version: &ApiVersion,
    path: &GraphPath,
    token: &str,
    body: Vec<u8>,
) -> Result<u16, TransportError> {
    let uri = format!(
        "https://graph.facebook.com/{}/{}",
        version.as_str(),
        path.as_str()
    );
    post_to(&uri, token, body).await
}

async fn post_to(uri: &str, token: &str, body: Vec<u8>) -> Result<u16, TransportError> {
    if token.is_empty() {
        return Err(TransportError);
    }
    let client = HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        timeout: Some(std::time::Duration::from_secs(30)),
        ..ClientOptions::default()
    });
    let request = Request::post(uri)
        .header(AUTHORIZATION, format!("Bearer {token}"))
        .header(CONTENT_TYPE, "application/json")
        .body(Bytes::from(body))
        .map_err(|_| TransportError)?;
    let response = client
        .execute(request, &CancellationToken::new())
        .await
        .map_err(|_| TransportError)?;
    Ok(response.status().as_u16())
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };
    #[tokio::test]
    async fn refuses_same_host_307_and_308_without_second_post() {
        for code in [307, 308] {
            let server = MockServer::start().await;
            Mock::given(method("POST"))
                .and(path("/start"))
                .respond_with(ResponseTemplate::new(code).insert_header("Location", "/target"))
                .expect(1)
                .mount(&server)
                .await;
            Mock::given(method("POST"))
                .and(path("/target"))
                .respond_with(ResponseTemplate::new(200))
                .expect(0)
                .mount(&server)
                .await;
            assert_eq!(
                post_to(&format!("{}/start", server.uri()), "token", b"{}".to_vec()).await,
                Ok(code)
            );
        }
    }
}
