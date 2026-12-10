//! Pinned Graph GET transport.
use bytes::Bytes;
use http::{
    Request, StatusCode,
    header::{AUTHORIZATION, HeaderValue},
};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, HttpxError, RedirectPolicy};
use noko_plugin_meta_core::{ApiVersion, GraphPath, GraphQuery, MAX_RESPONSE_BYTES, validate_json};
use tokio_util::sync::CancellationToken;

const GRAPH_ORIGIN: &str = "https://graph.facebook.com";

/// Execute a mock request against a validated loopback origin.
#[cfg(feature = "mock-provider")]
pub async fn get_mock(
    origin: &str,
    version: &ApiVersion,
    path: &GraphPath,
    query: &GraphQuery,
    token: &str,
    cancel: &CancellationToken,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    let url = noko_httpx::validate_endpoint(origin).map_err(|_| "invalid mock origin")?;
    let loopback = url
        .host_str()
        .and_then(|host| {
            host.trim_matches(['[', ']'])
                .parse::<std::net::IpAddr>()
                .ok()
        })
        .is_some_and(|ip| ip.is_loopback());
    if url.scheme() != "http"
        || !loopback
        || url.port().is_none()
        || url.path() != "/"
        || url.query().is_some()
        || url.fragment().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err("invalid mock origin");
    }
    let uri =
        graph_uri(version, path, query).replacen(GRAPH_ORIGIN, origin.trim_end_matches('/'), 1);
    get_from(&graph_client(), &uri, token, cancel, 1).await
}

/// Read one Graph object using a pinned HTTPS origin and bounded body.
pub async fn get(
    version: &ApiVersion,
    path: &GraphPath,
    token: &str,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    get_with_cancel(version, path, token, &CancellationToken::new()).await
}

/// Read a Graph object while respecting the caller cancellation token.
pub async fn get_with_cancel(
    version: &ApiVersion,
    path: &GraphPath,
    token: &str,
    cancel: &CancellationToken,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    get_with_query(version, path, &GraphQuery::default(), token, cancel).await
}

/// Read one object with validated query parameters and caller cancellation.
pub async fn get_with_query(
    version: &ApiVersion,
    path: &GraphPath,
    query: &GraphQuery,
    token: &str,
    cancel: &CancellationToken,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    get_graph(version, path, query, token, cancel, super::MAX_ATTEMPTS).await
}

/// Read one object on the pinned Graph origin without retrying the request.
pub async fn get_once_with_query(
    version: &ApiVersion,
    path: &GraphPath,
    query: &GraphQuery,
    token: &str,
    cancel: &CancellationToken,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    get_graph(version, path, query, token, cancel, 1).await
}

async fn get_graph(
    version: &ApiVersion,
    path: &GraphPath,
    query: &GraphQuery,
    token: &str,
    cancel: &CancellationToken,
    max_attempts: usize,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    if token.is_empty() {
        return Err("missing credential");
    }
    let uri = graph_uri(version, path, query);
    get_from(&graph_client(), &uri, token, cancel, max_attempts).await
}

fn graph_uri(version: &ApiVersion, path: &GraphPath, query: &GraphQuery) -> String {
    let mut uri = format!("{GRAPH_ORIGIN}/{}/{}", version.as_str(), path.as_str());
    let encoded = query.encode();
    if !encoded.is_empty() {
        uri.push('?');
        uri.push_str(&encoded);
    }
    uri
}

/// Follow a validated cursor on the fixed Graph host using the normal GET policy.
pub async fn get_next(
    next: &str,
    version: &ApiVersion,
    token: &str,
    cancel: &CancellationToken,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    get_next_with(next, version, token, cancel, |url| url.to_string()).await
}

async fn get_next_with(
    next: &str,
    version: &ApiVersion,
    token: &str,
    cancel: &CancellationToken,
    request_uri: impl FnOnce(&url::Url) -> String,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    if token.is_empty() {
        return Err("missing credential");
    }
    let url = super::cursor_from_next(next, "graph.facebook.com", version.as_str())?;
    GraphQuery::parse(url.query().unwrap_or(""))?;
    get_from(
        &graph_client(),
        &request_uri(&url),
        token,
        cancel,
        super::MAX_ATTEMPTS,
    )
    .await
}

fn graph_client() -> HttpxClient {
    HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        timeout: Some(std::time::Duration::from_secs(30)),
        ..ClientOptions::default()
    })
}

async fn get_from(
    client: &HttpxClient,
    uri: &str,
    token: &str,
    cancel: &CancellationToken,
    max_attempts: usize,
) -> Result<(StatusCode, Vec<u8>), &'static str> {
    let mut authorization =
        HeaderValue::from_str(&format!("Bearer {token}")).map_err(|_| "invalid request")?;
    authorization.set_sensitive(true);
    for attempt in 0..max_attempts {
        let request = Request::get(uri)
            .header(AUTHORIZATION, authorization.clone())
            .body(Bytes::new())
            .map_err(|_| "invalid request")?;
        let response = match client.execute(request, cancel).await {
            Ok(response) => response,
            Err(error) if attempt + 1 < max_attempts && retryable_error(&error) => {
                backoff(cancel, attempt).await?;
                continue;
            }
            Err(_) => return Err("transport failure"),
        };
        let status = response.status();
        let body = tokio::select! {
            () = cancel.cancelled() => return Err("cancelled"),
            body = noko_httpx::read_body(response, MAX_RESPONSE_BYTES as u64) => body.map_err(|_| "invalid response")?,
        };
        if super::retryable_status(status.as_u16()) && attempt + 1 < max_attempts {
            backoff(cancel, attempt).await?;
            continue;
        }
        validate_json(&body).map_err(|_| "invalid response")?;
        return Ok((status, body));
    }
    Err("transport failure")
}

async fn backoff(cancel: &CancellationToken, attempt: usize) -> Result<(), &'static str> {
    tokio::select! {
        () = cancel.cancelled() => Err("cancelled"),
        () = tokio::time::sleep(std::time::Duration::from_millis(200 * (1 << attempt))) => Ok(()),
    }
}

pub(crate) fn retryable_error(error: &HttpxError) -> bool {
    let HttpxError::Transport { failure, source } = error else {
        return false;
    };
    let stage = match failure.stage {
        noko_httpx::Stage::Dns => super::Stage::Dns,
        noko_httpx::Stage::Connect => super::Stage::Connect,
        noko_httpx::Stage::Tls => super::Stage::Tls,
        noko_httpx::Stage::RequestWriting | noko_httpx::Stage::RequestWritten => {
            super::Stage::RequestWriting
        }
        noko_httpx::Stage::Response => super::Stage::ResponseReading,
        noko_httpx::Stage::None => super::Stage::Other,
    };
    let mut cause: Option<&(dyn std::error::Error + 'static)> = Some(source.as_ref());
    while let Some(error) = cause {
        if let Some(error) = error.downcast_ref::<std::io::Error>() {
            let kind = match error.kind() {
                std::io::ErrorKind::TimedOut => super::Cause::Timeout,
                std::io::ErrorKind::NetworkUnreachable | std::io::ErrorKind::HostUnreachable => {
                    super::Cause::Offline
                }
                std::io::ErrorKind::ConnectionRefused => super::Cause::ConnectionRefused,
                std::io::ErrorKind::ConnectionReset => super::Cause::Reset,
                _ => super::Cause::Other,
            };
            if super::retryable(stage, kind) {
                return true;
            }
        }
        cause = error.source();
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{header, method, path, query_param},
    };

    #[cfg(feature = "mock-provider")]
    #[tokio::test]
    async fn mock_origin_rejects_empty_userinfo_before_dispatch() {
        let result = get_mock(
            "http://@127.0.0.1:1234/",
            &ApiVersion::parse("v25.0").unwrap(),
            &GraphPath::parse("me/adaccounts").unwrap(),
            &GraphQuery::default(),
            "fixture-token",
            &CancellationToken::new(),
        )
        .await;
        assert_eq!(result, Err("invalid mock origin"));
    }

    async fn readiness_response(status: u16, body: &'static str) -> (StatusCode, Vec<u8>) {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/v25.0/me/adaccounts"))
            .and(query_param("fields", "id"))
            .and(query_param("limit", "1"))
            .and(header("authorization", "Bearer fixture-token"))
            .respond_with(ResponseTemplate::new(status).set_body_string(body))
            .expect(1)
            .mount(&server)
            .await;
        let production = graph_uri(
            &ApiVersion::parse("v25.0").unwrap(),
            &GraphPath::parse("me/adaccounts").unwrap(),
            &GraphQuery::parse("fields=id&limit=1").unwrap(),
        );
        let endpoint = production
            .strip_prefix("https://graph.facebook.com/")
            .unwrap();
        let uri = format!("{}/{endpoint}", server.uri());
        let response = get_from(
            &graph_client(),
            &uri,
            "fixture-token",
            &CancellationToken::new(),
            1,
        )
        .await
        .unwrap();
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].url.query(), Some("fields=id&limit=1"));
        assert!(requests[0].body.is_empty());
        response
    }

    #[tokio::test]
    async fn next_page_validates_cursor_and_sends_exact_request() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/v25.0/123/insights"))
            .and(query_param("after", "fixture-cursor"))
            .and(query_param("limit", "2"))
            .and(header("authorization", "Bearer fixture-token"))
            .respond_with(ResponseTemplate::new(200).set_body_string(r#"{"data":[{"id":"1"}]}"#))
            .expect(1)
            .mount(&server)
            .await;
        let version = ApiVersion::parse("v25.0").unwrap();
        let cancel = CancellationToken::new();
        let map =
            |url: &url::Url| format!("{}{}?{}", server.uri(), url.path(), url.query().unwrap());
        let (status, body) = get_next_with(
            "https://graph.facebook.com/v25.0/123/insights?after=fixture-cursor&limit=2",
            &version,
            "fixture-token",
            &cancel,
            map,
        )
        .await
        .unwrap();
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body, br#"{"data":[{"id":"1"}]}"#);
        for invalid in [
            "https://evil.example/v25.0/123/insights?after=x",
            "http://graph.facebook.com/v25.0/123/insights?after=x",
            "https://graph.facebook.com/v24.0/123/insights?after=x",
            "https://graph.facebook.com/v25.0/123/insights?access_token=secret",
        ] {
            assert!(
                get_next_with(invalid, &version, "fixture-token", &cancel, map)
                    .await
                    .is_err()
            );
        }
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(
            requests[0].url.query(),
            Some("after=fixture-cursor&limit=2")
        );
        assert!(requests[0].body.is_empty());
    }

    #[tokio::test]
    async fn readiness_get_sends_only_the_bounded_account_query() {
        let (status, bytes) = readiness_response(200, r#"{"data":[{"id":"act_123"}]}"#).await;
        let response: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(status, StatusCode::OK);
        assert_eq!(response["data"][0]["id"], "act_123");
    }

    #[tokio::test]
    async fn readiness_get_stops_after_the_first_retryable_response() {
        let (status, _) = readiness_response(503, r#"{"error":{"code":2}}"#).await;
        assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
    }

    #[tokio::test]
    async fn server_error_is_retried_at_most_three_times() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/object"))
            .respond_with(ResponseTemplate::new(503).set_body_string("{}"))
            .expect(3)
            .mount(&server)
            .await;
        let client = HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::RefuseRedirects,
            ..ClientOptions::default()
        });
        let result = get_from(
            &client,
            &format!("{}/object", server.uri()),
            "token",
            &CancellationToken::new(),
            crate::MAX_ATTEMPTS,
        )
        .await
        .expect("response");
        assert_eq!(result.0, StatusCode::SERVICE_UNAVAILABLE);
    }
    #[tokio::test]
    async fn cancelled_backoff_returns_immediately() {
        let cancel = CancellationToken::new();
        cancel.cancel();
        assert_eq!(backoff(&cancel, 0).await, Err("cancelled"));
    }
    #[test]
    fn timeout_during_dns_retries_but_other_dns_failure_does_not() {
        let failure = noko_httpx::DispatchFailure {
            stage: noko_httpx::Stage::Dns,
            last_stage: noko_httpx::Stage::Dns,
            bytes_written: false,
            reused_conn: false,
            status: None,
        };
        let timeout = HttpxError::Transport {
            failure,
            source: Box::new(std::io::Error::from(std::io::ErrorKind::TimedOut)),
        };
        let other = HttpxError::Transport {
            failure,
            source: Box::new(std::io::Error::other("dns failure")),
        };
        assert!(retryable_error(&timeout));
        assert!(!retryable_error(&other));
    }
}
