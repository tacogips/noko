#![forbid(unsafe_code)]

use bytes::Bytes;
use http::{Request, StatusCode, header::AUTHORIZATION};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy};
use noko_plugin_meta_core::{ApiVersion, GraphPath, MAX_RESPONSE_BYTES, validate_json};
use tokio_util::sync::CancellationToken;

/// Perform exactly one DELETE against the pinned Graph origin without following redirects.
pub async fn delete(
    version: &ApiVersion,
    path: &GraphPath,
    token: &str,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    delete_with_cancel(version, path, token, &CancellationToken::new()).await
}

/// Perform one DELETE while observing caller cancellation.
pub async fn delete_with_cancel(
    version: &ApiVersion,
    path: &GraphPath,
    token: &str,
    cancel: &CancellationToken,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    if token.is_empty() {
        return Err("missing credential");
    }
    let client = HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        timeout: Some(std::time::Duration::from_secs(30)),
        ..ClientOptions::default()
    });
    let uri = graph_uri(version, path);
    delete_once(&client, &uri, token, cancel).await
}

fn graph_uri(version: &ApiVersion, path: &GraphPath) -> String {
    format!(
        "https://graph.facebook.com/{}/{}",
        version.as_str(),
        path.as_str()
    )
}

async fn delete_once(
    client: &HttpxClient,
    uri: &str,
    token: &str,
    cancel: &CancellationToken,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    let request = Request::delete(uri)
        .header(AUTHORIZATION, format!("Bearer {token}"))
        .body(Bytes::new())
        .map_err(|_| "invalid request")?;
    let response = client
        .execute(request, cancel)
        .await
        .map_err(|_| "transport failure")?;
    let status = response.status();
    if status.is_redirection() {
        return Err("redirect refused");
    }
    let body = tokio::select! {
        () = cancel.cancelled() => return Err("cancelled"),
        body = noko_httpx::read_body(response, MAX_RESPONSE_BYTES as u64) => body.map_err(|_| "invalid response")?,
    };
    validate_json(&body).map_err(|_| "invalid response")?;
    Ok((status, body))
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{header, method, path},
    };
    #[tokio::test]
    async fn delete_once_sends_one_exact_request_and_bounds_responses() {
        for (status, body, expected) in [
            (200, "{\"success\":true}".to_owned(), Ok(StatusCode::OK)),
            (
                400,
                "{\"error\":{\"code\":100}}".to_owned(),
                Ok(StatusCode::BAD_REQUEST),
            ),
            (503, "{}".to_owned(), Ok(StatusCode::SERVICE_UNAVAILABLE)),
            (
                200,
                "x".repeat(MAX_RESPONSE_BYTES + 1),
                Err("invalid response"),
            ),
        ] {
            let server = MockServer::start().await;
            Mock::given(method("DELETE"))
                .and(path("/v25.0/123"))
                .and(header("authorization", "Bearer fixture-token"))
                .respond_with(ResponseTemplate::new(status).set_body_string(body))
                .expect(1)
                .mount(&server)
                .await;
            let production = graph_uri(
                &ApiVersion::parse("v25.0").unwrap(),
                &GraphPath::parse("123").unwrap(),
            );
            let endpoint = production
                .strip_prefix("https://graph.facebook.com/")
                .unwrap();
            let uri = format!("{}/{endpoint}", server.uri());
            let client = HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..ClientOptions::default()
            });
            let result =
                delete_once(&client, &uri, "fixture-token", &CancellationToken::new()).await;
            assert_eq!(result.map(|(status, _)| status), expected);
            let requests = server.received_requests().await.unwrap();
            assert_eq!(requests.len(), 1);
            assert!(requests[0].body.is_empty());
            assert!(requests[0].url.query().is_none());
        }
    }

    #[tokio::test]
    async fn delete_refuses_same_host_redirect_without_second_request() {
        for code in [307, 308] {
            let server = MockServer::start().await;
            Mock::given(method("DELETE"))
                .and(path("/source"))
                .respond_with(
                    ResponseTemplate::new(code)
                        .insert_header("Location", format!("{}/destination", server.uri())),
                )
                .expect(1)
                .mount(&server)
                .await;
            Mock::given(method("DELETE"))
                .and(path("/destination"))
                .respond_with(ResponseTemplate::new(200))
                .expect(0)
                .mount(&server)
                .await;
            let client = HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..ClientOptions::default()
            });
            let result = delete_once(
                &client,
                &format!("{}/source", server.uri()),
                "test-token",
                &CancellationToken::new(),
            )
            .await;
            assert_eq!(result, Err("redirect refused"));
        }
    }
}
