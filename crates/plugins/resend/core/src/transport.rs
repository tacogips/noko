//! Fail-closed redirect and destination policy for Resend operations.
use http::{Method, header::REFERER};
use noko_httpx::{IpGuard, PublicIpGuard, RedirectPolicy, RedirectRules};
use std::{net::IpAddr, sync::Arc};

/// The only authority an authenticated redirect may name.
const API_HOST: &str = "api.resend.com";

/// Addresses a dispatch may connect to.
///
/// Only code selects this: no environment variable, argument or configuration
/// file reaches it, and the shipped binaries always use [`Network::Public`].
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Network {
    /// Publicly routable addresses only.
    #[default]
    Public,
    /// Loopback only, for offline provider fixtures.
    LoopbackFixture,
}

struct LoopbackOnly;
impl IpGuard for LoopbackOnly {
    fn validate_ip(&self, ip: IpAddr) -> Result<(), HttpxError> {
        if ip.is_loopback() {
            Ok(())
        } else {
            Err(HttpxError::SsrfBlocked { ip })
        }
    }
}

/// Mutations never redirect; authenticated reads stay on the Resend origin.
#[must_use]
pub fn redirect_policy(method: &Method) -> RedirectPolicy {
    if *method != Method::GET {
        return RedirectPolicy::RefuseRedirects;
    }
    RedirectPolicy::Follow(RedirectRules {
        hosts: vec![API_HOST.to_owned()],
        same_host_only: true,
        keep_credentials_on_same_host: true,
        sensitive_headers: vec![REFERER],
        max_redirects: 10,
        ..RedirectRules::default()
    })
}

use bytes::Bytes;
use http::{Request, StatusCode};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, HttpxError};
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use url::Url;

/// Errors intentionally omit provider response and transport details, which may
/// contain credentials.
#[derive(Debug, thiserror::Error)]
pub enum ExecuteError {
    #[error("invalid Resend request")]
    InvalidRequest,
    #[error("Resend transport failed")]
    Transport,
    #[error("Resend mutation redirect refused")]
    RedirectRefused,
    #[error("Resend response exceeded its size limit or could not be read")]
    ResponseBody,
}

pub struct Response {
    pub status: StatusCode,
    pub body: Vec<u8>,
}

/// Dispatch using the foundation HTTP/1 client, which opens a fresh connection
/// per request. Non-retryable mutations are dispatched exactly once.
pub async fn execute(
    request: Request<Bytes>,
    cancel: &CancellationToken,
    max_body: u64,
) -> Result<Response, ExecuteError> {
    execute_on(Network::Public, request, cancel, max_body).await
}

/// [`execute`] with a bounded total deadline.
pub async fn execute_with_timeout(
    request: Request<Bytes>,
    cancel: &CancellationToken,
    max_body: u64,
    timeout: Duration,
) -> Result<Response, ExecuteError> {
    execute_on_with_timeout(Network::Public, request, cancel, max_body, timeout).await
}

/// [`execute`] with a code-selected destination class.
#[doc(hidden)]
pub async fn execute_on(
    network: Network,
    request: Request<Bytes>,
    cancel: &CancellationToken,
    max_body: u64,
) -> Result<Response, ExecuteError> {
    execute_on_with_timeout(network, request, cancel, max_body, Duration::from_secs(30)).await
}

/// [`execute_on`] with a bounded total deadline.
#[doc(hidden)]
pub async fn execute_on_with_timeout(
    network: Network,
    request: Request<Bytes>,
    cancel: &CancellationToken,
    max_body: u64,
    timeout: Duration,
) -> Result<Response, ExecuteError> {
    let retry = crate::retry::allows_retry(
        request.method(),
        request.headers().contains_key("idempotency-key"),
    );
    let attempts = if retry { crate::retry::MAX_ATTEMPTS } else { 1 };
    let redirect = redirect_policy(request.method());
    dispatch(
        network, request, cancel, max_body, attempts, redirect, timeout,
    )
    .await
}

/// Execute a bodyless GET exactly once, refusing redirects.
///
/// Use this for bounded readiness checks that must not dispatch again after a
/// provider error. The caller supplies the trusted endpoint and cancellation.
pub async fn execute_read_once(
    request: Request<Bytes>,
    cancel: &CancellationToken,
    max_body: u64,
) -> Result<Response, ExecuteError> {
    execute_read_once_on(Network::Public, request, cancel, max_body).await
}

/// [`execute_read_once`] with a code-selected destination class.
#[doc(hidden)]
pub async fn execute_read_once_on(
    network: Network,
    request: Request<Bytes>,
    cancel: &CancellationToken,
    max_body: u64,
) -> Result<Response, ExecuteError> {
    if request.method() != Method::GET || !request.body().is_empty() {
        return Err(ExecuteError::InvalidRequest);
    }
    dispatch(
        network,
        request,
        cancel,
        max_body,
        1,
        RedirectPolicy::RefuseRedirects,
        Duration::from_secs(30),
    )
    .await
}

/// The public guard, except that an `http` request whose initial URL is a
/// literal loopback address may reach exactly that origin. This keeps the
/// documented `RESEND_BASE_URL` local-mock contract working for the shipped
/// binaries; redirects and every other address stay public-only.
struct OriginScopedPublicIpGuard(Option<(IpAddr, u16)>);

fn literal_ip(url: &Url) -> Option<IpAddr> {
    url.host_str()?
        .trim_start_matches('[')
        .trim_end_matches(']')
        .parse()
        .ok()
}

impl IpGuard for OriginScopedPublicIpGuard {
    fn validate_ip(&self, ip: IpAddr) -> Result<(), HttpxError> {
        PublicIpGuard.validate_ip(ip)
    }

    fn validate_endpoint_ip(&self, url: &Url, ip: IpAddr, port: u16) -> Result<(), HttpxError> {
        if url.scheme() == "http" && self.0 == Some((ip, port)) && literal_ip(url) == Some(ip) {
            return Ok(());
        }
        self.validate_ip(ip)
    }
}

async fn dispatch(
    network: Network,
    request: Request<Bytes>,
    cancel: &CancellationToken,
    max_body: u64,
    attempts: usize,
    redirect: RedirectPolicy,
    timeout: Duration,
) -> Result<Response, ExecuteError> {
    // Check the raw authority before URL normalization can remove empty userinfo.
    let uri = request.uri().to_string();
    if uri
        .split_once("://")
        .and_then(|(_, rest)| rest.split(['/', '?', '#']).next())
        .is_some_and(|authority| authority.contains('@'))
    {
        return Err(ExecuteError::InvalidRequest);
    }
    let initial = Url::parse(&uri).map_err(|_| ExecuteError::InvalidRequest)?;
    let approved = literal_ip(&initial)
        .filter(|ip| {
            initial.scheme() == "http"
                && (*ip == IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)
                    || *ip == IpAddr::V6(std::net::Ipv6Addr::LOCALHOST))
        })
        .zip(initial.port_or_known_default());
    let deadline = tokio::time::Instant::now() + timeout;
    let (parts, body) = request.into_parts();
    let ip_guard: Arc<dyn IpGuard> = match network {
        Network::Public => Arc::new(OriginScopedPublicIpGuard(approved)),
        Network::LoopbackFixture => Arc::new(LoopbackOnly),
    };
    let client = HttpxClient::new(ClientOptions {
        redirect,
        timeout: Some(timeout),
        header_timeout: Some(timeout),
        ip_guard: Some(ip_guard),
        ..ClientOptions::default()
    });
    for attempt in 0..attempts {
        let mut builder = Request::builder()
            .method(parts.method.clone())
            .uri(parts.uri.clone())
            .version(parts.version);
        if let Some(headers) = builder.headers_mut() {
            *headers = parts.headers.clone();
        }
        let request = builder
            .body(body.clone())
            .map_err(|_| ExecuteError::InvalidRequest)?;
        let result = tokio::select! {
            _ = cancel.cancelled() => return Err(ExecuteError::Transport),
            result = tokio::time::timeout_at(deadline, client.execute(request, cancel)) =>
                result.map_err(|_| ExecuteError::Transport)?,
        };
        let response = match result {
            Ok(response) => response,
            Err(HttpxError::RedirectRefused { .. }) => return Err(ExecuteError::RedirectRefused),
            Err(HttpxError::SsrfBlocked { .. }) => return Err(ExecuteError::Transport),
            Err(_) if attempt + 1 < attempts && !cancel.is_cancelled() => continue,
            Err(_) => return Err(ExecuteError::Transport),
        };
        let status = response.status();
        if parts.method != Method::GET && status.is_redirection() {
            return Err(ExecuteError::RedirectRefused);
        }
        if (status == StatusCode::TOO_MANY_REQUESTS || status.is_server_error())
            && attempt + 1 < attempts
            && !cancel.is_cancelled()
        {
            continue;
        }
        let body = tokio::select! {
            _ = cancel.cancelled() => return Err(ExecuteError::ResponseBody),
            result = tokio::time::timeout_at(deadline, noko_httpx::read_body(response, max_body)) =>
                result.map_err(|_| ExecuteError::ResponseBody)?.map_err(|_| ExecuteError::ResponseBody)?,
        };
        return Ok(Response { status, body });
    }
    Err(ExecuteError::Transport)
}

#[cfg(test)]
mod guard_tests {
    use super::*;

    #[test]
    fn guard_only_permits_the_exact_approved_origin() {
        let ip: IpAddr = "127.0.0.1".parse().unwrap();
        let guard = OriginScopedPublicIpGuard(Some((ip, 8080)));
        for (url, address, port, allowed) in [
            ("http://127.0.0.1:8080/", "127.0.0.1", 8080, true),
            ("http://127.0.0.1:8081/", "127.0.0.1", 8081, false),
            ("https://127.0.0.1:8080/", "127.0.0.1", 8080, false),
            ("http://localhost:8080/", "127.0.0.1", 8080, false),
            ("http://127.0.0.2:8080/", "127.0.0.2", 8080, false),
        ] {
            assert_eq!(
                guard
                    .validate_endpoint_ip(&Url::parse(url).unwrap(), address.parse().unwrap(), port)
                    .is_ok(),
                allowed
            );
        }
    }
}
