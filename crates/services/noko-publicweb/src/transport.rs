//! Direct, DNS-pinned HTTPS requests with manually admitted redirects.
use crate::dns::{AdmittedDestination, ResolveError, Resolver, ResolverService};
use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::{Request, StatusCode, header};
use hyper_util::rt::TokioIo;
use std::{
    future::Future,
    pin::Pin,
    sync::{Arc, OnceLock},
    time::Duration,
};
use tokio::{net::TcpStream, time::Instant};
use tokio_rustls::TlsConnector;
use tokio_util::sync::CancellationToken;

/// Allowed HTTP methods.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Method {
    Get,
    Head,
}

/// Request limits and optional conditional headers.
#[derive(Clone, Copy)]
pub struct FetchOptions<'a> {
    pub method: Method,
    pub timeout: Duration,
    pub body_limit: usize,
    pub blocked_hosts: &'a [&'a str],
    pub allowed_url_pattern: Option<&'a str>,
    pub if_none_match: Option<&'a str>,
    pub if_modified_since: Option<&'a str>,
}
impl Default for FetchOptions<'_> {
    fn default() -> Self {
        Self {
            method: Method::Get,
            timeout: Duration::from_secs(30),
            body_limit: 2_000_000,
            blocked_hosts: &[],
            allowed_url_pattern: None,
            if_none_match: None,
            if_modified_since: None,
        }
    }
}
/// A successful terminal response.
pub struct FetchResponse {
    pub status: u16,
    pub url: String,
    pub headers: hyper::HeaderMap,
    pub body: Vec<u8>,
}
/// Fail-closed fetch errors.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FetchError {
    InvalidOptions,
    /// The browser session has exhausted its network budget.
    BudgetExceeded,
    InvalidPattern,
    PatternMismatch,
    Resolve(ResolveError),
    Cancelled,
    Deadline,
    Connect,
    PeerMismatch,
    Tls,
    Http,
    HeadersTooLarge,
    BodyTooLarge,
    InvalidRedirect,
    TooManyRedirects,
    Status(u16),
}

fn invalid_conditional_headers(options: &FetchOptions<'_>) -> bool {
    [options.if_none_match, options.if_modified_since]
        .into_iter()
        .flatten()
        .any(|value| value.contains(['\r', '\n']))
}
fn check_headers(headers: &hyper::HeaderMap) -> Result<(), FetchError> {
    let size = headers
        .iter()
        .try_fold(0usize, |total, (name, value)| {
            total.checked_add(name.as_str().len() + value.as_bytes().len() + 4)
        })
        .ok_or(FetchError::HeadersTooLarge)?;
    if size > 65_536 {
        Err(FetchError::HeadersTooLarge)
    } else {
        Ok(())
    }
}
fn append_body(body: &mut Vec<u8>, data: &[u8], limit: usize) -> Result<(), FetchError> {
    if data.len() > limit.saturating_sub(body.len()) {
        return Err(FetchError::BodyTooLarge);
    }
    body.extend_from_slice(data);
    Ok(())
}
struct HopResponse {
    status: StatusCode,
    headers: hyper::HeaderMap,
    body: Vec<u8>,
}
trait Transport: Send + Sync {
    fn send<'a>(
        &'a self,
        destination: &'a AdmittedDestination,
        opts: &'a FetchOptions<'a>,
        deadline: Instant,
    ) -> Pin<Box<dyn Future<Output = Result<HopResponse, FetchError>> + Send + 'a>>;
}
#[derive(Default)]
struct DirectTransport {
    #[cfg(test)]
    config: Option<Arc<rustls::ClientConfig>>,
}
/// Process-wide client configuration trusting the public web roots.
fn shared_tls_config() -> Arc<rustls::ClientConfig> {
    static CONFIG: OnceLock<Arc<rustls::ClientConfig>> = OnceLock::new();
    Arc::clone(CONFIG.get_or_init(|| {
        let roots =
            rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        let mut config = rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth();
        // Sharing the configuration must not link separate fetches through
        // session resumption: every connection performs a full handshake.
        config.resumption = rustls::client::Resumption::disabled();
        Arc::new(config)
    }))
}

/// `Host` value for one hop: the serialized host (IPv6 literals keep their
/// brackets), with the port only when it differs from the scheme default.
fn host_header(url: &::url::Url) -> Option<String> {
    let host = url.host_str()?;
    Some(
        url.port()
            .map_or_else(|| host.to_owned(), |port| format!("{host}:{port}")),
    )
}

struct AbortOnDrop(tokio::task::JoinHandle<()>);
impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}
impl Transport for DirectTransport {
    fn send<'a>(
        &'a self,
        destination: &'a AdmittedDestination,
        opts: &'a FetchOptions<'a>,
        deadline: Instant,
    ) -> Pin<Box<dyn Future<Output = Result<HopResponse, FetchError>> + Send + 'a>> {
        Box::pin(self.send_request(destination, opts, deadline, None))
    }
}
impl DirectTransport {
    /// Configurations injected by tests bypass, and never populate, the shared cache.
    fn tls_config(&self) -> Arc<rustls::ClientConfig> {
        #[cfg(test)]
        if let Some(config) = &self.config {
            return Arc::clone(config);
        }
        shared_tls_config()
    }

    async fn send_exa(
        &self,
        destination: &AdmittedDestination,
        authorization: header::HeaderValue,
        body: Bytes,
        deadline: Instant,
    ) -> Result<FetchResponse, FetchError> {
        let options = FetchOptions {
            timeout: deadline.saturating_duration_since(Instant::now()),
            body_limit: 500_000,
            ..FetchOptions::default()
        };
        let response = self
            .send_request(destination, &options, deadline, Some((authorization, body)))
            .await?;
        if response.status.is_redirection() {
            return Err(FetchError::InvalidRedirect);
        }
        Ok(FetchResponse {
            status: response.status.as_u16(),
            url: destination.url.to_string(),
            headers: response.headers,
            body: response.body,
        })
    }

    async fn send_request(
        &self,
        destination: &AdmittedDestination,
        opts: &FetchOptions<'_>,
        deadline: Instant,
        post: Option<(header::HeaderValue, Bytes)>,
    ) -> Result<HopResponse, FetchError> {
        if invalid_conditional_headers(opts) {
            return Err(FetchError::InvalidOptions);
        }
        let connect_deadline = deadline.min(Instant::now() + Duration::from_secs(10));
        let socket =
            tokio::time::timeout_at(connect_deadline, TcpStream::connect(destination.address))
                .await
                .map_err(|_| FetchError::Deadline)?
                .map_err(|_| FetchError::Connect)?;
        if socket.peer_addr().map_err(|_| FetchError::Connect)? != destination.address {
            return Err(FetchError::PeerMismatch);
        }
        let host = destination
            .url
            .host_str()
            .ok_or(FetchError::Tls)?
            .trim_matches(['[', ']']);
        let server_name = rustls::pki_types::ServerName::try_from(host.to_owned())
            .map_err(|_| FetchError::Tls)?;
        let connector = TlsConnector::from(self.tls_config());
        let tls = tokio::time::timeout_at(connect_deadline, connector.connect(server_name, socket))
            .await
            .map_err(|_| FetchError::Deadline)?
            .map_err(|_| FetchError::Tls)?;
        let (mut sender, connection) = hyper::client::conn::http1::Builder::new()
            .max_buf_size(65_536)
            .handshake(TokioIo::new(tls))
            .await
            .map_err(|_| FetchError::Http)?;
        let _connection = AbortOnDrop(tokio::spawn(async move {
            let _ = connection.await;
        }));
        let mut path = destination.url.path().to_owned();
        if let Some(query) = destination.url.query() {
            path.push('?');
            path.push_str(query);
        }
        let mut request = Request::builder()
            .method(if post.is_some() {
                "POST"
            } else {
                match opts.method {
                    Method::Get => "GET",
                    Method::Head => "HEAD",
                }
            })
            .uri(path)
            .header(
                header::HOST,
                host_header(&destination.url).ok_or(FetchError::Http)?,
            );
        if let Some(value) = opts.if_none_match {
            request = request.header(header::IF_NONE_MATCH, value);
        }
        if let Some(value) = opts.if_modified_since {
            request = request.header(header::IF_MODIFIED_SINCE, value);
        }
        let body = if let Some((authorization, body)) = post {
            request = request
                .header(header::AUTHORIZATION, authorization)
                .header(header::CONTENT_TYPE, "application/json");
            body
        } else {
            Bytes::new()
        };
        let mut response = sender
            .send_request(
                request
                    .body(Full::new(body))
                    .map_err(|_| FetchError::InvalidOptions)?,
            )
            .await
            .map_err(|_| FetchError::Http)?;
        check_headers(response.headers())?;
        let status = response.status();
        let headers = response.headers().clone();
        let mut body = Vec::new();
        if status == StatusCode::OK && opts.method != Method::Head {
            while let Some(frame) = response.body_mut().frame().await {
                let frame = frame.map_err(|_| FetchError::Http)?;
                if let Some(data) = frame.data_ref() {
                    append_body(&mut body, data, opts.body_limit)?;
                }
            }
        }
        Ok(HopResponse {
            status,
            headers,
            body,
        })
    }
}
/// Remaining browser-session network budget, charged for every redirect hop.
pub struct FetchBudget {
    pub requests_remaining: usize,
    pub bytes_remaining: usize,
}

/// HTTPS fetcher using direct connections and the supplied guarded resolver.
pub struct Fetcher<R> {
    resolver: ResolverService<R>,
}
impl<R: Resolver> Fetcher<R> {
    pub fn new(resolver: ResolverService<R>) -> Self {
        Self { resolver }
    }
    /// Fetch one URL, manually following at most three redirects.
    pub async fn fetch(
        &self,
        url: &str,
        options: &FetchOptions<'_>,
        cancel: &CancellationToken,
    ) -> Result<FetchResponse, FetchError> {
        self.fetch_with(url, options, cancel, &DirectTransport::default())
            .await
    }
    async fn fetch_with<T: Transport>(
        &self,
        url: &str,
        options: &FetchOptions<'_>,
        cancel: &CancellationToken,
        transport: &T,
    ) -> Result<FetchResponse, FetchError> {
        self.fetch_with_budget(url, options, cancel, transport, None)
            .await
    }

    /// Fetch through the same guarded transport while accounting for every hop.
    pub async fn fetch_budgeted(
        &self,
        url: &str,
        options: &FetchOptions<'_>,
        cancel: &CancellationToken,
        budget: &mut FetchBudget,
    ) -> Result<FetchResponse, FetchError> {
        self.fetch_with_budget(
            url,
            options,
            cancel,
            &DirectTransport::default(),
            Some(budget),
        )
        .await
    }

    async fn fetch_with_budget<T: Transport>(
        &self,
        url: &str,
        options: &FetchOptions<'_>,
        cancel: &CancellationToken,
        transport: &T,
        mut budget: Option<&mut FetchBudget>,
    ) -> Result<FetchResponse, FetchError> {
        let mut chain = HopSession::new(self, options, cancel)?;
        let mut result = chain
            .start_with(url, transport, budget.as_deref_mut())
            .await?;
        loop {
            match result {
                GuardedHop::Terminal(response) => return Ok(response),
                GuardedHop::Redirect { continuation, .. } => {
                    result = chain
                        .continue_with(continuation, transport, budget.as_deref_mut())
                        .await?;
                }
            }
        }
    }
}

mod hop;
pub use hop::{GuardedHop, HopContinuation, HopSession};

#[cfg(test)]
mod tests;

pub(super) const EXA_ENDPOINT: &str = "https://openrouter.ai/api/v1/chat/completions";

#[cfg(test)]
tokio::task_local! {
    static EXA_LOOPBACK: (std::net::SocketAddr, Option<Arc<rustls::ClientConfig>>);
}

/// One fixed-origin authenticated request through the same pinned direct TLS transport.
pub(crate) async fn exa_post(
    authorization: header::HeaderValue,
    body: Bytes,
    deadline: Instant,
    cancel: &CancellationToken,
) -> Result<FetchResponse, FetchError> {
    let resolver = ResolverService::new(crate::dns::SystemResolver);
    let operation = async {
        #[cfg(test)]
        if let Ok((address, config)) = EXA_LOOPBACK.try_with(Clone::clone) {
            if !address.ip().is_loopback() || address.port() == 0 {
                return Err(FetchError::Connect);
            }
            let mut url = ::url::Url::parse(EXA_ENDPOINT).map_err(|_| FetchError::Connect)?;
            url.set_host(Some("safe.example"))
                .map_err(|_| FetchError::Connect)?;
            let destination = AdmittedDestination { url, address };
            return DirectTransport { config }
                .send_exa(&destination, authorization, body, deadline)
                .await;
        }
        let destination = resolver
            .admit(EXA_ENDPOINT, &[], deadline, cancel)
            .await
            .map_err(FetchError::Resolve)?;
        DirectTransport::default()
            .send_exa(&destination, authorization, body, deadline)
            .await
    };
    tokio::select! { biased; () = cancel.cancelled() => Err(FetchError::Cancelled), () = tokio::time::sleep_until(deadline) => Err(FetchError::Deadline), result = operation => result }
}
