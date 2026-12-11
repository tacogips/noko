//! Graph API requests and single-attempt transport.
use bytes::Bytes;
use http::{Method, Request};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy};
use tokio_util::sync::CancellationToken;

/// Instagram Graph authentication host selection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LoginMode {
    Facebook,
    Instagram,
}

/// Construct a request confined to the appropriate Graph API origin.
pub fn graph_request(
    mode: LoginMode,
    method: Method,
    path: &str,
    token: &str,
    body: Bytes,
) -> Result<Request<Bytes>, &'static str> {
    if path.is_empty()
        || path.starts_with('/')
        || path.contains(['#', '\\'])
        || path.split('/').any(|p| p == "." || p == "..")
        || token.is_empty()
    {
        return Err("CONFIG_INVALID");
    }
    let base = match mode {
        LoginMode::Facebook => "https://graph.facebook.com/v26.0/",
        LoginMode::Instagram => "https://graph.instagram.com/v26.0/",
    };
    let url = url::Url::parse(base)
        .map_err(|_| "CONFIG_INVALID")?
        .join(path)
        .map_err(|_| "CONFIG_INVALID")?;
    let expected_host = match mode {
        LoginMode::Facebook => "graph.facebook.com",
        LoginMode::Instagram => "graph.instagram.com",
    };
    if url.scheme() != "https"
        || url.host_str() != Some(expected_host)
        || url.port().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
        || !url.path().starts_with("/v26.0/")
        || url
            .query_pairs()
            .any(|(key, _)| key.eq_ignore_ascii_case("access_token"))
        || url.fragment().is_some()
    {
        return Err("CONFIG_INVALID");
    }
    Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
        .body(body)
        .map_err(|_| "CONFIG_INVALID")
}

/// Execute once, refuse redirects and server errors, and cap the response body.
pub async fn execute_once(
    request: Request<Bytes>,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, &'static str> {
    #[cfg(feature = "mock-provider")]
    let request = mock_request(request)?;
    let client = HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        ..ClientOptions::default()
    });
    let response = client
        .execute(request, cancel)
        .await
        .map_err(|_| "TRANSPORT_FAILED")?;
    if !response.status().is_success() {
        return Err("TRANSPORT_FAILED");
    }
    noko_httpx::read_body(response, 4 * 1024 * 1024)
        .await
        .map(|b| b.to_vec())
        .map_err(|_| "TRANSPORT_FAILED")
}

#[cfg(feature = "mock-provider")]
static MOCK_ORIGIN: std::sync::OnceLock<String> = std::sync::OnceLock::new();

/// Install the loopback mock origin for this process (mock-provider builds only).
///
/// The binary reads its environment and calls this once at startup; library code
/// never reads the process environment. Later calls are ignored.
#[cfg(feature = "mock-provider")]
pub fn set_mock_origin(origin: String) {
    let _ = MOCK_ORIGIN.set(origin);
}

// This seam is absent from normal builds and accepts only loopback IPs.
#[cfg(feature = "mock-provider")]
fn mock_request(mut request: Request<Bytes>) -> Result<Request<Bytes>, &'static str> {
    let Some(origin) = MOCK_ORIGIN.get() else {
        return Ok(request);
    };
    let url = noko_httpx::validate_endpoint(origin).map_err(|_| "CONFIG_INVALID")?;
    let loopback = match url.host() {
        Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
        Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
        _ => false,
    };
    if url.scheme() != "http" || !loopback || url.path() != "/" {
        return Err("CONFIG_INVALID");
    }
    let target = request.uri().path_and_query().ok_or("CONFIG_INVALID")?;
    *request.uri_mut() = format!("{}{target}", origin.trim_end_matches('/'))
        .parse()
        .map_err(|_| "CONFIG_INVALID")?;
    Ok(request)
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};
    #[test]
    fn origins_are_pinned() {
        assert!(
            graph_request(
                LoginMode::Facebook,
                Method::GET,
                "me/media",
                "token",
                Bytes::new()
            )
            .is_ok()
        );
        assert!(
            graph_request(
                LoginMode::Facebook,
                Method::GET,
                "me/media?limit=10",
                "token",
                Bytes::new()
            )
            .is_ok()
        );
        for path in [
            "../other",
            "//bad.example/x",
            "https://bad.example/x",
            "x?access_token=1",
            "http://graph.instagram.com/v26.0/me",
            "https://graph.instagram.com:8443/v26.0/me",
            "https://user:pw@graph.instagram.com/v26.0/me",
            "https://graph.instagram.com/v25.0/me",
        ] {
            assert!(
                graph_request(
                    LoginMode::Instagram,
                    Method::GET,
                    path,
                    "token",
                    Bytes::new()
                )
                .is_err()
            );
        }
    }
    #[tokio::test]
    async fn failures_do_not_retry_or_follow_redirects() {
        for status in [500, 307] {
            let server = MockServer::start().await;
            Mock::given(method("GET"))
                .respond_with(ResponseTemplate::new(status).insert_header("Location", "/again"))
                .expect(1)
                .mount(&server)
                .await;
            let request = Request::get(server.uri())
                .body(Bytes::new())
                .expect("request");
            assert_eq!(
                execute_once(request, &CancellationToken::new()).await,
                Err("TRANSPORT_FAILED")
            );
        }
    }
}
