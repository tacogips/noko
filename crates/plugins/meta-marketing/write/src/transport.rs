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
    let uri = graph_uri(version, path);
    post_to(&uri, token, body).await
}

fn graph_uri(version: &ApiVersion, path: &GraphPath) -> String {
    graph_uri_at("https://graph.facebook.com", version, path)
}

fn graph_uri_at(origin: &str, version: &ApiVersion, path: &GraphPath) -> String {
    format!("{origin}/{}/{}", version.as_str(), path.as_str())
}

#[cfg(test)]
pub(crate) async fn post_once_at(
    origin: &str,
    version: &ApiVersion,
    path: &GraphPath,
    token: &str,
    body: Vec<u8>,
) -> Result<u16, TransportError> {
    post_to(&graph_uri_at(origin, version, path), token, body).await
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
        matchers::{body_bytes, header, method, path},
    };
    #[tokio::test]
    async fn post_once_sends_one_exact_mutation_and_returns_success_or_failure() {
        for status in [200, 400, 503] {
            let server = MockServer::start().await;
            let body = br#"{"status":"PAUSED"}"#.to_vec();
            Mock::given(method("POST"))
                .and(path("/v25.0/123"))
                .and(header("authorization", "Bearer fixture-token"))
                .and(header("content-type", "application/json"))
                .and(body_bytes(body.clone()))
                .respond_with(ResponseTemplate::new(status))
                .expect(1)
                .mount(&server)
                .await;
            assert_eq!(
                post_once_at(
                    &server.uri(),
                    &ApiVersion::parse("v25.0").unwrap(),
                    &GraphPath::parse("123").unwrap(),
                    "fixture-token",
                    body,
                )
                .await,
                Ok(status)
            );
            assert_eq!(server.received_requests().await.unwrap().len(), 1);
        }
    }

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
