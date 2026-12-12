#![forbid(unsafe_code)]
//! Scrape backend selection and guarded direct fetching.
#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;
use bytes::Bytes;
use http::{HeaderMap, Request, Response, header::LOCATION};
pub use noko_httpx::validate_endpoint;
use noko_plugin_web_core::{
    ssrf::{self, BackendKind, ExecContext, SsrfPolicyError, WebMode},
    transport,
};
use std::error::Error;
use url::Url;

/// Supported scrape backend names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Backend {
    Http,
    Firecrawl,
    Zenrows,
    Kitesurf,
    Playwright,
    AgentBrowser,
}

/// Hosted provider credentials and acquisition options, supplied explicitly by the caller.
pub struct HostedOptions<'a> {
    pub backend: Backend,
    pub base_url: &'a Url,
    pub target: &'a Url,
    pub api_key: &'a str,
    pub account_id: Option<&'a str>,
    pub render_js: bool,
}

fn invalid_hosted() -> std::io::Error {
    std::io::Error::new(
        std::io::ErrorKind::InvalidInput,
        "invalid hosted scraper request",
    )
}

fn hosted_request(options: &HostedOptions<'_>) -> Result<(Url, Request<Bytes>), std::io::Error> {
    for url in [options.base_url, options.target] {
        if !matches!(url.scheme(), "http" | "https")
            || url.host_str().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
        {
            return Err(invalid_hosted());
        }
    }
    if noko_httpx::validate_endpoint(options.base_url.as_str()).is_err()
        || options.api_key.is_empty()
    {
        return Err(invalid_hosted());
    }
    let mut endpoint = options.base_url.clone();
    endpoint.set_query(None);
    endpoint.set_fragment(None);
    let mut request = Request::builder();
    let body = match options.backend {
        Backend::Firecrawl => {
            endpoint
                .path_segments_mut()
                .map_err(|_| invalid_hosted())?
                .pop_if_empty()
                .extend(["v1", "scrape"]);
            request = request
                .method("POST")
                .header(
                    http::header::AUTHORIZATION,
                    format!("Bearer {}", options.api_key),
                )
                .header(http::header::CONTENT_TYPE, "application/json");
            let mut body = serde_json::json!({"url": options.target.as_str(), "formats": ["html"]});
            body.sort_all_objects();
            serde_json::to_vec(&body).map_err(|_| invalid_hosted())?
        }
        Backend::Zenrows => {
            endpoint
                .path_segments_mut()
                .map_err(|_| invalid_hosted())?
                .pop_if_empty()
                .extend(["v1", ""]);
            endpoint
                .query_pairs_mut()
                .append_pair("apikey", options.api_key)
                .append_pair("url", options.target.as_str())
                .append_pair(
                    "js_render",
                    if options.render_js { "true" } else { "false" },
                );
            Vec::new()
        }
        Backend::Kitesurf => {
            let account = options
                .account_id
                .filter(|s| !s.is_empty())
                .ok_or_else(invalid_hosted)?;
            endpoint
                .path_segments_mut()
                .map_err(|_| invalid_hosted())?
                .pop_if_empty()
                .extend(["accounts", account, "browser-run", "content"]);
            endpoint
                .query_pairs_mut()
                .append_pair("browser", "kitesurf");
            request = request
                .method("POST")
                .header(
                    http::header::AUTHORIZATION,
                    format!("Bearer {}", options.api_key),
                )
                .header(http::header::CONTENT_TYPE, "application/json");
            serde_json::to_vec(&serde_json::json!({"url": options.target.as_str()}))
                .map_err(|_| invalid_hosted())?
        }
        _ => return Err(invalid_hosted()),
    };
    Ok((
        endpoint,
        request
            .body(Bytes::from(body))
            .map_err(|_| invalid_hosted())?,
    ))
}

fn decode_hosted(backend: Backend, body: &[u8]) -> Result<String, std::io::Error> {
    match backend {
        Backend::Zenrows => String::from_utf8(body.to_vec()).map_err(|_| invalid_hosted()),
        Backend::Firecrawl => {
            let value: serde_json::Value =
                serde_json::from_slice(body).map_err(|_| invalid_hosted())?;
            let data = &value["data"];
            data.get("html")
                .or_else(|| data.get("rawHtml"))
                .or_else(|| data.get("markdown"))
                .and_then(serde_json::Value::as_str)
                .map(str::to_owned)
                .ok_or_else(invalid_hosted)
        }
        Backend::Kitesurf => {
            let value: serde_json::Value =
                serde_json::from_slice(body).map_err(|_| invalid_hosted())?;
            if value.get("success") == Some(&serde_json::Value::Bool(false)) {
                return Err(invalid_hosted());
            }
            value
                .as_str()
                .or_else(|| value.get("result").and_then(serde_json::Value::as_str))
                .map(str::to_owned)
                .ok_or_else(invalid_hosted)
        }
        _ => Err(invalid_hosted()),
    }
}

/// Fetch through a hosted provider; workflow mode is rejected before request construction or dispatch.
pub async fn fetch_hosted_provider(
    options: &HostedOptions<'_>,
    context: ExecContext,
    allow_private: bool,
    limit: usize,
) -> Result<String, std::io::Error> {
    fetch_hosted_with_connector(
        options,
        context,
        allow_private,
        limit,
        async |url, request, limit| {
            transport::send_standalone(url, request, limit, context, allow_private).await
        },
    )
    .await
}

async fn fetch_hosted_with_connector(
    options: &HostedOptions<'_>,
    context: ExecContext,
    allow_private: bool,
    limit: usize,
    mut send: impl AsyncFnMut(
        &Url,
        Request<Bytes>,
        usize,
    ) -> Result<Response<Vec<u8>>, Box<dyn Error + Send + Sync>>,
) -> Result<String, std::io::Error> {
    authorize(options.backend, context, allow_private).map_err(|_| {
        std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "hosted scraper forbidden",
        )
    })?;
    let (endpoint, request) = hosted_request(options)?;
    let response = send(&endpoint, request, limit)
        .await
        .map_err(|_| std::io::Error::other("hosted scraper request failed"))?;
    if response.status().is_redirection() || !response.status().is_success() {
        return Err(std::io::Error::other(
            "hosted scraper returned an unsuccessful response",
        ));
    }
    decode_hosted(options.backend, response.body())
}

#[cfg(test)]
mod hosted_connector_tests;

/// Validate policy before a backend starts. Browser egress is unavailable until a
/// sandbox can enforce all traffic through a guarded proxy.
pub fn authorize(
    backend: Backend,
    context: ExecContext,
    allow_private: bool,
) -> Result<(), SsrfPolicyError> {
    let kind = match backend {
        Backend::Http => BackendKind::DirectHttp,
        Backend::Firecrawl | Backend::Zenrows | Backend::Kitesurf => BackendKind::HostedScraper,
        Backend::Playwright | Backend::AgentBrowser => BackendKind::LocalBrowser {
            guarded_proxy: false,
        },
    };
    ssrf::check_backend(context, kind, allow_private)
}

/// Send a credentialed hosted-scraper request in standalone mode.
/// Redirects are refused to prevent credentials crossing origins.
pub async fn fetch_hosted(
    backend: Backend,
    endpoint: &Url,
    api_key: &str,
    context: ExecContext,
    allow_private: bool,
    limit: usize,
) -> Result<Response<Vec<u8>>, Box<dyn Error + Send + Sync>> {
    if !matches!(
        backend,
        Backend::Firecrawl | Backend::Zenrows | Backend::Kitesurf
    ) {
        return Err(
            std::io::Error::new(std::io::ErrorKind::InvalidInput, "not a hosted scraper").into(),
        );
    }
    authorize(backend, context, allow_private).map_err(|_| {
        std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "hosted scraper forbidden",
        )
    })?;
    let request = Request::builder()
        .header(http::header::AUTHORIZATION, format!("Bearer {api_key}"))
        .body(Bytes::new())?;
    let response =
        transport::send_standalone(endpoint, request, limit, context, allow_private).await?;
    if response.status().is_redirection() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "hosted scraper redirect refused",
        )
        .into());
    }
    Ok(response)
}

/// Follow a public HTTP fetch, validating every hop before sending it.
pub async fn fetch(
    url: Url,
    headers: HeaderMap,
    limit: usize,
) -> Result<Response<Vec<u8>>, Box<dyn Error + Send + Sync>> {
    fetch_with_final_url(url, headers, limit)
        .await
        .map(|(response, _)| response)
}

/// Fetch and return the final validated URL alongside the response.
pub async fn fetch_with_final_url(
    url: Url,
    headers: HeaderMap,
    limit: usize,
) -> Result<(Response<Vec<u8>>, Url), Box<dyn Error + Send + Sync>> {
    fetch_with_connector(url, headers, limit, transport::send_public).await
}

async fn fetch_with_connector(
    mut url: Url,
    mut headers: HeaderMap,
    limit: usize,
    mut send: impl AsyncFnMut(
        &Url,
        Request<Bytes>,
        usize,
    ) -> Result<Response<Vec<u8>>, Box<dyn Error + Send + Sync>>,
) -> Result<(Response<Vec<u8>>, Url), Box<dyn Error + Send + Sync>> {
    for hop in 0..=10 {
        let mut request = Request::builder().body(Bytes::new())?;
        *request.headers_mut() = headers.clone();
        let response = send(&url, request, limit).await?;
        if !response.status().is_redirection() {
            return Ok((response, url));
        }
        let location = response
            .headers()
            .get(LOCATION)
            .ok_or_else(|| {
                std::io::Error::new(std::io::ErrorKind::InvalidData, "redirect missing location")
            })?
            .to_str()?;
        let target = url.join(location)?;
        if (location.starts_with("//") || location.contains("://"))
            && location
                .split(['/', '?', '#'])
                .nth(2)
                .is_some_and(|authority| authority.contains('@'))
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "userinfo forbidden",
            )
            .into());
        }
        ssrf::check_redirect_count(WebMode::FetchHttp, hop + 1)
            .map_err(|_| std::io::Error::other("redirect limit exceeded"))?;
        if !matches!(target.scheme(), "http" | "https")
            || !target.username().is_empty()
            || target.password().is_some()
            || (url.scheme() == "https" && target.scheme() != "https")
        {
            return Err(
                std::io::Error::new(std::io::ErrorKind::InvalidInput, "unsafe redirect").into(),
            );
        }
        ssrf::strip_cross_origin_headers(
            &mut headers,
            url.origin() == target.origin(),
            url.query().is_some() || !url.username().is_empty() || url.password().is_some(),
        );
        headers.remove(http::header::HOST);
        url = target;
    }
    Err(std::io::Error::other("redirect limit exceeded").into())
}

#[cfg(test)]
mod direct_tests;

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn workflow_rejects_delegated_and_unguarded_backends() {
        for backend in [
            Backend::Firecrawl,
            Backend::Zenrows,
            Backend::Kitesurf,
            Backend::Playwright,
            Backend::AgentBrowser,
        ] {
            assert!(authorize(backend, ExecContext::WorkflowPlugin, false).is_err());
        }
        assert!(authorize(Backend::Http, ExecContext::WorkflowPlugin, true).is_err());
    }

    #[test]
    fn hosted_origin_requires_https_or_loopback_ip_http() {
        let target = Url::parse("https://site.example/").unwrap();
        for (input, allowed) in [
            ("https://provider.example/", true),
            ("http://127.0.0.1:1234/", true),
            // The URL parser canonicalizes these numeric spellings to 127.0.0.1.
            ("http://2130706433:1234/", true),
            ("http://0x7f.1:1234/", true),
            ("http://[::1]:1234/", true),
            ("http://localhost:1234/", false),
            ("http://example.com/", false),
            ("https://user@provider.example/", false),
        ] {
            let base = Url::parse(input).unwrap();
            let options = HostedOptions {
                backend: Backend::Firecrawl,
                base_url: &base,
                target: &target,
                api_key: "synthetic",
                account_id: None,
                render_js: false,
            };
            assert_eq!(hosted_request(&options).is_ok(), allowed, "{input}");
        }
    }

    #[test]
    fn hosted_provider_contracts() {
        let base = Url::parse("https://provider.example/api").unwrap();
        let target = Url::parse("https://site.example/article").unwrap();
        for backend in [Backend::Firecrawl, Backend::Zenrows, Backend::Kitesurf] {
            let options = HostedOptions {
                backend,
                base_url: &base,
                target: &target,
                api_key: "test-secret",
                account_id: Some("account-1"),
                render_js: true,
            };
            let (url, request) = hosted_request(&options).unwrap();
            match backend {
                Backend::Firecrawl => {
                    assert_eq!(url.path(), "/api/v1/scrape");
                    assert_eq!(request.method(), http::Method::POST);
                    assert_eq!(
                        serde_json::from_slice::<serde_json::Value>(request.body()).unwrap()["formats"],
                        serde_json::json!(["html"])
                    );
                    assert_eq!(
                        decode_hosted(backend, br#"{"data":{"html":"ok"}}"#).unwrap(),
                        "ok"
                    );
                }
                Backend::Zenrows => {
                    assert_eq!(url.path(), "/api/v1/");
                    assert!(
                        url.query_pairs()
                            .any(|(key, value)| key == "apikey" && value == "test-secret")
                    );
                    assert!(request.headers().get(http::header::AUTHORIZATION).is_none());
                    assert_eq!(decode_hosted(backend, b"ok").unwrap(), "ok");
                }
                Backend::Kitesurf => {
                    assert_eq!(url.path(), "/api/accounts/account-1/browser-run/content");
                    assert_eq!(url.query(), Some("browser=kitesurf"));
                    assert_eq!(
                        decode_hosted(backend, br#"{"success":true,"result":"ok"}"#).unwrap(),
                        "ok"
                    );
                    assert!(
                        decode_hosted(
                            backend,
                            br#"{"success":false,"errors":[{"message":"test-secret"}]}"#
                        )
                        .unwrap_err()
                        .to_string()
                        .find("test-secret")
                        .is_none()
                    );
                }
                _ => unreachable!(),
            }
        }
    }

    #[tokio::test]
    async fn workflow_provider_is_rejected_before_connect() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = Url::parse(&format!("http://{}", listener.local_addr().unwrap())).unwrap();
        let target = Url::parse("https://site.example").unwrap();
        for backend in [Backend::Firecrawl, Backend::Zenrows, Backend::Kitesurf] {
            let options = HostedOptions {
                backend,
                base_url: &base,
                target: &target,
                api_key: "test-secret",
                account_id: Some("account-1"),
                render_js: false,
            };
            let error = fetch_hosted_provider(&options, ExecContext::WorkflowPlugin, false, 1024)
                .await
                .unwrap_err();
            assert_eq!(error.kind(), std::io::ErrorKind::PermissionDenied);
        }
        assert!(
            tokio::time::timeout(std::time::Duration::from_millis(30), listener.accept())
                .await
                .is_err()
        );
    }
}
