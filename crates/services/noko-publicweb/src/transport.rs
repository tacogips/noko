//! Direct, DNS-pinned HTTPS requests with manually admitted redirects.
use crate::dns::{AdmittedDestination, ResolveError, Resolver, ResolverService};
use bytes::Bytes;
use http_body_util::{BodyExt, Empty};
use hyper::{Request, StatusCode, header};
use hyper_util::rt::TokioIo;
use noko_regexpx::{RegexOptions, Regexpx};
use std::{future::Future, pin::Pin, sync::Arc, time::Duration};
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
    Status,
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
        Box::pin(async move {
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
            let roots =
                rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
            let config = rustls::ClientConfig::builder()
                .with_root_certificates(roots)
                .with_no_client_auth();
            #[cfg(test)]
            let config = self.config.clone().unwrap_or_else(|| Arc::new(config));
            #[cfg(not(test))]
            let config = Arc::new(config);
            let connector = TlsConnector::from(config);
            let tls =
                tokio::time::timeout_at(connect_deadline, connector.connect(server_name, socket))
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
                .method(match opts.method {
                    Method::Get => "GET",
                    Method::Head => "HEAD",
                })
                .uri(path)
                .header(
                    header::HOST,
                    destination.url.host_str().ok_or(FetchError::Http)?,
                );
            if let Some(value) = opts.if_none_match {
                request = request.header(header::IF_NONE_MATCH, value);
            }
            if let Some(value) = opts.if_modified_since {
                request = request.header(header::IF_MODIFIED_SINCE, value);
            }
            let mut response = sender
                .send_request(
                    request
                        .body(Empty::<Bytes>::new())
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
        if options.timeout < Duration::from_millis(1)
            || options.timeout > Duration::from_secs(120)
            || !(1..=8_000_000).contains(&options.body_limit)
            || invalid_conditional_headers(options)
        {
            return Err(FetchError::InvalidOptions);
        }
        let pattern = options
            .allowed_url_pattern
            .map(|p| {
                if p.len() > 1024 {
                    return Err(FetchError::InvalidPattern);
                }
                Regexpx::compile(&format!("\\A(?:{p})\\z"), RegexOptions::default())
                    .map_err(|_| FetchError::InvalidPattern)
            })
            .transpose()?;
        let deadline = Instant::now() + options.timeout;
        let operation = async {
            let mut current = url.to_owned();
            for redirects in 0..=3 {
                let mut hop_options = *options;
                if let Some(remaining) = budget.as_deref_mut() {
                    if remaining.requests_remaining == 0 || remaining.bytes_remaining == 0 {
                        return Err(FetchError::BudgetExceeded);
                    }
                    remaining.requests_remaining -= 1;
                    hop_options.body_limit = hop_options.body_limit.min(remaining.bytes_remaining);
                }
                let admitted = self
                    .resolver
                    .admit(&current, options.blocked_hosts, deadline, cancel)
                    .await
                    .map_err(FetchError::Resolve)?;
                if let Some(pattern) = &pattern
                    && !pattern
                        .is_match(admitted.url.as_str())
                        .map_err(|_| FetchError::InvalidPattern)?
                {
                    return Err(FetchError::PatternMismatch);
                }
                let response = transport.send(&admitted, &hop_options, deadline).await?;
                if let Some(remaining) = budget.as_deref_mut() {
                    remaining.bytes_remaining -= response.body.len();
                }
                match response.status {
                    StatusCode::OK | StatusCode::NOT_MODIFIED => {
                        return Ok(FetchResponse {
                            status: response.status.as_u16(),
                            url: admitted.url.to_string(),
                            headers: response.headers,
                            body: if response.status == StatusCode::NOT_MODIFIED {
                                Vec::new()
                            } else {
                                response.body
                            },
                        });
                    }
                    StatusCode::MOVED_PERMANENTLY
                    | StatusCode::FOUND
                    | StatusCode::SEE_OTHER
                    | StatusCode::TEMPORARY_REDIRECT
                    | StatusCode::PERMANENT_REDIRECT => {
                        if redirects == 3 {
                            return Err(FetchError::TooManyRedirects);
                        }
                        let location = response
                            .headers
                            .get(header::LOCATION)
                            .ok_or(FetchError::InvalidRedirect)?
                            .to_str()
                            .map_err(|_| FetchError::InvalidRedirect)?;
                        if location.len() > 4096
                            || location
                                .chars()
                                .any(|c| c.is_control() || c.is_whitespace())
                        {
                            return Err(FetchError::InvalidRedirect);
                        }
                        if location.contains('\\') {
                            return Err(FetchError::InvalidRedirect);
                        }
                        let absolute = if location.starts_with("//") {
                            Some(format!("https:{location}"))
                        } else if location.contains("://") {
                            Some(location.to_owned())
                        } else {
                            if location
                                .split(['/', '?', '#'])
                                .next()
                                .is_some_and(|part| part.contains(':'))
                            {
                                return Err(FetchError::InvalidRedirect);
                            }
                            None
                        };
                        if let Some(raw) = absolute {
                            crate::url::parse_destination(&raw, options.blocked_hosts)
                                .map_err(|_| FetchError::InvalidRedirect)?;
                        }
                        current = admitted
                            .url
                            .join(location)
                            .map_err(|_| FetchError::InvalidRedirect)?
                            .to_string();
                    }
                    _ => return Err(FetchError::Status),
                }
            }
            Err(FetchError::TooManyRedirects)
        };
        tokio::select! { biased; () = cancel.cancelled() => Err(FetchError::Cancelled), () = tokio::time::sleep_until(deadline) => Err(FetchError::Deadline), result = operation => result }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{io, net::IpAddr, sync::Mutex};
    // Throwaway self-signed certificate for safe.example; test fixture only.
    const CERT_HEX: &str = "308201793082011ea00302010202140910e00c835a62195b2910fae41c6bfe4646b52b300a06082a8648ce3d04030230173115301306035504030c0c736166652e6578616d706c65301e170d3236313133303133333730365a170d3336313132373133333730365a30173115301306035504030c0c736166652e6578616d706c653059301306072a8648ce3d020106082a8648ce3d030107034200044ab442ce1c004dda476fab305b1d80392551b8d249d41435e48d7099908521abc18b2daf17168c98fb70dc843334aeca24ddc8f9375a61194c876612969977a6a3483046301d0603551d0e04160414fe99649a257e532d2a1ab9ea8055ad49e66b6fc530170603551d110410300e820c736166652e6578616d706c65300c0603551d130101ff04023000300a06082a8648ce3d0403020349003046022100b99aa03529731d51b0a3346b203f2ee0ac1426e3b53b6bf18d806fee34ceb7cf022100b4ff2087502f5830be961c2aa69eb6f6b6c1e8075fc0686085a24e8ceb988991";
    const KEY_HEX: &str = "308187020100301306072a8648ce3d020106082a8648ce3d030107046d306b0201010420e9a6a01d759600af4f499997df6e181c50be7570f61ab5f4b0fe762ef72f4f6aa144034200044ab442ce1c004dda476fab305b1d80392551b8d249d41435e48d7099908521abc18b2daf17168c98fb70dc843334aeca24ddc8f9375a61194c876612969977a6";
    fn decode(hex: &str) -> Vec<u8> {
        hex.as_bytes()
            .as_chunks::<2>()
            .0
            .iter()
            .map(|chunk| u8::from_str_radix(std::str::from_utf8(chunk).unwrap(), 16).unwrap())
            .collect()
    }
    struct FakeResolver;
    impl Resolver for FakeResolver {
        fn lookup(
            &self,
            host: String,
        ) -> Pin<Box<dyn Future<Output = io::Result<Vec<IpAddr>>> + Send>> {
            Box::pin(async move {
                Ok(vec![
                    if host == "unsafe.example" {
                        "127.0.0.1"
                    } else {
                        "8.8.8.8"
                    }
                    .parse()
                    .unwrap(),
                ])
            })
        }
    }
    struct Mock {
        responses: Mutex<Vec<(u16, Option<&'static str>)>>,
        seen: Mutex<Vec<(String, std::net::SocketAddr)>>,
    }
    impl Transport for Mock {
        fn send<'a>(
            &'a self,
            dest: &'a AdmittedDestination,
            _: &'a FetchOptions<'a>,
            _: Instant,
        ) -> Pin<Box<dyn Future<Output = Result<HopResponse, FetchError>> + Send + 'a>> {
            Box::pin(async move {
                self.seen
                    .lock()
                    .unwrap()
                    .push((dest.url.to_string(), dest.address));
                let (status, location) = self.responses.lock().unwrap().remove(0);
                let mut headers = hyper::HeaderMap::new();
                if let Some(value) = location {
                    headers.insert(header::LOCATION, value.parse().unwrap());
                }
                Ok(HopResponse {
                    status: StatusCode::from_u16(status).unwrap(),
                    headers,
                    body: vec![42],
                })
            })
        }
    }
    fn mock(responses: Vec<(u16, Option<&'static str>)>) -> Mock {
        Mock {
            responses: Mutex::new(responses),
            seen: Mutex::new(Vec::new()),
        }
    }
    fn fetcher() -> Fetcher<FakeResolver> {
        Fetcher::new(ResolverService::new(FakeResolver))
    }
    struct SizedTransport(usize);
    impl Transport for SizedTransport {
        fn send<'a>(
            &'a self,
            _: &'a AdmittedDestination,
            opts: &'a FetchOptions<'a>,
            _: Instant,
        ) -> Pin<Box<dyn Future<Output = Result<HopResponse, FetchError>> + Send + 'a>> {
            Box::pin(async move {
                let mut body = Vec::new();
                append_body(&mut body, &vec![42; self.0], opts.body_limit)?;
                Ok(HopResponse {
                    status: StatusCode::OK,
                    headers: hyper::HeaderMap::new(),
                    body,
                })
            })
        }
    }
    #[tokio::test]
    async fn browser_response_and_total_byte_boundaries() {
        let size = crate::browser::MAX_RESPONSE_BYTES;
        let options = FetchOptions {
            body_limit: size,
            ..FetchOptions::default()
        };
        let cancel = CancellationToken::new();
        let mut budget = FetchBudget {
            requests_remaining: 100,
            bytes_remaining: crate::browser::MAX_TOTAL_BYTES,
        };
        for _ in 0..10 {
            assert!(
                fetcher()
                    .fetch_with_budget(
                        "https://safe.example/",
                        &options,
                        &cancel,
                        &SizedTransport(size),
                        Some(&mut budget)
                    )
                    .await
                    .is_ok()
            );
        }
        assert_eq!(budget.bytes_remaining, 0);
        assert!(matches!(
            fetcher()
                .fetch_with_budget(
                    "https://safe.example/",
                    &options,
                    &cancel,
                    &SizedTransport(1),
                    Some(&mut budget)
                )
                .await,
            Err(FetchError::BudgetExceeded)
        ));
        let mut budget = FetchBudget {
            requests_remaining: 100,
            bytes_remaining: crate::browser::MAX_TOTAL_BYTES,
        };
        assert!(matches!(
            fetcher()
                .fetch_with_budget(
                    "https://safe.example/",
                    &options,
                    &cancel,
                    &SizedTransport(size + 1),
                    Some(&mut budget)
                )
                .await,
            Err(FetchError::BodyTooLarge)
        ));
    }
    #[tokio::test]
    async fn browser_redirect_rechecks_owner_allowlist() {
        let transport = mock(vec![(302, Some("https://other.example/"))]);
        let options = FetchOptions {
            allowed_url_pattern: Some("https://safe\\.example/.*"),
            ..FetchOptions::default()
        };
        let mut budget = FetchBudget {
            requests_remaining: 100,
            bytes_remaining: 100,
        };
        let result = fetcher()
            .fetch_with_budget(
                "https://safe.example/",
                &options,
                &CancellationToken::new(),
                &transport,
                Some(&mut budget),
            )
            .await;
        assert!(matches!(result, Err(FetchError::PatternMismatch)));
        let seen = transport.seen.lock().unwrap();
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].0, "https://safe.example/");
        assert_eq!(budget.requests_remaining, 98);
    }

    #[tokio::test]
    async fn browser_budget_counts_redirect_hops() {
        let transport = mock(vec![(302, Some("https://safe.example/final")), (200, None)]);
        let mut budget = FetchBudget {
            requests_remaining: 2,
            bytes_remaining: 10,
        };
        let result = fetcher()
            .fetch_with_budget(
                "https://safe.example/",
                &FetchOptions::default(),
                &CancellationToken::new(),
                &transport,
                Some(&mut budget),
            )
            .await;
        assert!(result.is_ok());
        assert_eq!(budget.requests_remaining, 0);
        assert_eq!(budget.bytes_remaining, 8);
        let transport = mock(vec![(302, Some("https://safe.example/final")), (200, None)]);
        let mut budget = FetchBudget {
            requests_remaining: 1,
            bytes_remaining: 10,
        };
        let result = fetcher()
            .fetch_with_budget(
                "https://safe.example/",
                &FetchOptions::default(),
                &CancellationToken::new(),
                &transport,
                Some(&mut budget),
            )
            .await;
        assert!(matches!(result, Err(FetchError::BudgetExceeded)));
        assert_eq!(transport.seen.lock().unwrap().len(), 1);
    }

    #[tokio::test]
    async fn redirects_are_readmitted_and_pinned() {
        let transport = mock(vec![(302, Some("https://unsafe.example/"))]);
        let result = fetcher()
            .fetch_with(
                "https://safe.example/",
                &FetchOptions::default(),
                &CancellationToken::new(),
                &transport,
            )
            .await;
        assert!(matches!(
            result,
            Err(FetchError::Resolve(ResolveError::BlockedDestination))
        ));
        assert_eq!(transport.seen.lock().unwrap().len(), 1);
        let transport = mock(vec![(301, Some("/second")), (304, None)]);
        let result = fetcher()
            .fetch_with(
                "https://safe.example/",
                &FetchOptions::default(),
                &CancellationToken::new(),
                &transport,
            )
            .await
            .unwrap();
        assert_eq!(result.status, 304);
        assert!(result.body.is_empty());
        let seen = transport.seen.lock().unwrap();
        assert_eq!(seen.len(), 2);
        assert_eq!(seen[1].0, "https://safe.example/second");
        assert_eq!(seen[1].1, "8.8.8.8:443".parse().unwrap());
    }
    #[tokio::test]
    async fn limits_pattern_headers_and_redirects() {
        let transport = mock(vec![(302, Some("/x")); 4]);
        assert!(matches!(
            fetcher()
                .fetch_with(
                    "https://safe.example/",
                    &FetchOptions::default(),
                    &CancellationToken::new(),
                    &transport
                )
                .await,
            Err(FetchError::TooManyRedirects)
        ));
        let opts = FetchOptions {
            allowed_url_pattern: Some("https://safe\\.example/ok"),
            ..FetchOptions::default()
        };
        let transport = mock(vec![(302, Some("/bad"))]);
        assert!(matches!(
            fetcher()
                .fetch_with(
                    "https://safe.example/ok",
                    &opts,
                    &CancellationToken::new(),
                    &transport
                )
                .await,
            Err(FetchError::PatternMismatch)
        ));
        let opts = FetchOptions {
            if_none_match: Some("x\r\ny"),
            ..FetchOptions::default()
        };
        assert!(matches!(
            fetcher()
                .fetch_with(
                    "https://safe.example/",
                    &opts,
                    &CancellationToken::new(),
                    &transport
                )
                .await,
            Err(FetchError::InvalidOptions)
        ));
        let cancel = CancellationToken::new();
        cancel.cancel();
        assert!(matches!(
            fetcher()
                .fetch_with(
                    "https://safe.example/",
                    &FetchOptions::default(),
                    &cancel,
                    &transport
                )
                .await,
            Err(FetchError::Cancelled)
        ));
    }
    #[tokio::test]
    async fn direct_connection_sends_original_sni_and_rejects_untrusted_tls() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let mut acceptor = rustls::server::Acceptor::default();
            loop {
                socket.readable().await.unwrap();
                let mut buffer = [0u8; 8192];
                match socket.try_read(&mut buffer) {
                    Ok(0) => panic!("client closed before ClientHello"),
                    Ok(n) => {
                        acceptor
                            .read_tls(&mut std::io::Cursor::new(&buffer[..n]))
                            .unwrap();
                        if let Some(accepted) = acceptor.accept().unwrap() {
                            return accepted.client_hello().server_name().unwrap().to_owned();
                        }
                    }
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => (),
                    Err(e) => panic!("read failed: {e}"),
                }
            }
        });
        let admitted = AdmittedDestination {
            url: ::url::Url::parse("https://safe.example/").unwrap(),
            address,
        };
        let options = FetchOptions::default();
        let result = DirectTransport::default()
            .send(&admitted, &options, Instant::now() + Duration::from_secs(5))
            .await;
        assert!(matches!(result, Err(FetchError::Tls)));
        assert_eq!(server.await.unwrap(), "safe.example");
    }

    #[tokio::test]
    async fn redirect_rejects_legacy_numeric_spelling_before_normalization() {
        let transport = mock(vec![(302, Some("https://134744072/"))]);
        assert!(matches!(
            fetcher()
                .fetch_with(
                    "https://safe.example/",
                    &FetchOptions::default(),
                    &CancellationToken::new(),
                    &transport
                )
                .await,
            Err(FetchError::InvalidRedirect)
        ));
    }
    #[tokio::test]
    async fn direct_transport_rejects_header_injection_before_connecting() {
        let admitted = AdmittedDestination {
            url: ::url::Url::parse("https://safe.example/").unwrap(),
            address: "127.0.0.1:1".parse().unwrap(),
        };
        let options = FetchOptions {
            if_modified_since: Some("bad\r\nInjected: x"),
            ..FetchOptions::default()
        };
        assert!(matches!(
            DirectTransport::default()
                .send(&admitted, &options, Instant::now() + Duration::from_secs(1))
                .await,
            Err(FetchError::InvalidOptions)
        ));
    }
    struct Stalled;
    impl Transport for Stalled {
        fn send<'a>(
            &'a self,
            _: &'a AdmittedDestination,
            _: &'a FetchOptions<'a>,
            _: Instant,
        ) -> Pin<Box<dyn Future<Output = Result<HopResponse, FetchError>> + Send + 'a>> {
            Box::pin(std::future::pending())
        }
    }
    #[tokio::test]
    async fn stalled_transport_obeys_deadline_and_cancellation() {
        let options = FetchOptions {
            timeout: Duration::from_millis(10),
            ..FetchOptions::default()
        };
        assert!(matches!(
            fetcher()
                .fetch_with(
                    "https://safe.example/",
                    &options,
                    &CancellationToken::new(),
                    &Stalled
                )
                .await,
            Err(FetchError::Deadline)
        ));
        let token = CancellationToken::new();
        let cancel = token.clone();
        let task = tokio::spawn(async move {
            tokio::task::yield_now().await;
            cancel.cancel();
        });
        assert!(matches!(
            fetcher()
                .fetch_with(
                    "https://safe.example/",
                    &FetchOptions::default(),
                    &token,
                    &Stalled
                )
                .await,
            Err(FetchError::Cancelled)
        ));
        task.await.unwrap();
    }

    #[test]
    fn response_limits_enforce_boundaries_across_frames() {
        let mut body = Vec::new();
        append_body(&mut body, b"abc", 5).unwrap();
        append_body(&mut body, b"de", 5).unwrap();
        assert_eq!(
            append_body(&mut body, b"f", 5),
            Err(FetchError::BodyTooLarge)
        );
        assert_eq!(body, b"abcde");
        let mut headers = hyper::HeaderMap::new();
        headers.insert(
            "x",
            hyper::header::HeaderValue::from_bytes(&vec![b'a'; 65_531]).unwrap(),
        );
        assert!(check_headers(&headers).is_ok());
        headers.insert("y", hyper::header::HeaderValue::from_static("a"));
        assert_eq!(check_headers(&headers), Err(FetchError::HeadersTooLarge));
    }

    #[derive(Debug)]
    struct FixtureTime;
    impl rustls::time_provider::TimeProvider for FixtureTime {
        fn current_time(&self) -> Option<rustls::pki_types::UnixTime> {
            Some(rustls::pki_types::UnixTime::since_unix_epoch(
                Duration::from_secs(1_800_000_000),
            ))
        }
    }

    #[tokio::test]
    async fn trusted_tls_authenticates_original_host_and_preserves_sni_and_host() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let certificate = rustls::pki_types::CertificateDer::from(decode(CERT_HEX));
        let key = rustls::pki_types::PrivatePkcs8KeyDer::from(decode(KEY_HEX));
        let server_config = rustls::ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(vec![certificate.clone()], key.into())
            .unwrap();
        let mut roots = rustls::RootCertStore::empty();
        roots.add(certificate).unwrap();
        let provider = rustls::crypto::CryptoProvider::get_default()
            .unwrap()
            .clone();
        let client_config =
            rustls::ClientConfig::builder_with_details(provider, Arc::new(FixtureTime))
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_root_certificates(roots)
                .with_no_client_auth();
        let transport = DirectTransport {
            config: Some(Arc::new(client_config)),
        };
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let mut tls = tokio_rustls::TlsAcceptor::from(Arc::new(server_config))
                .accept(socket)
                .await
                .unwrap();
            assert_eq!(tls.get_ref().1.server_name(), Some("safe.example"));
            let mut request = Vec::new();
            let mut chunk = [0; 1024];
            while !request.ends_with(b"\r\n\r\n") {
                let n = tls.read(&mut chunk).await.unwrap();
                assert!(n > 0 && request.len() + n <= 8192);
                request.extend_from_slice(&chunk[..n]);
            }
            let request = std::str::from_utf8(&request).unwrap();
            assert!(request.starts_with("GET /resource?q=1 HTTP/1.1\r\n"));
            assert!(
                request
                    .lines()
                    .any(|line| line.eq_ignore_ascii_case("host: safe.example"))
            );
            tls.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                .await
                .unwrap();
        });
        let admitted = AdmittedDestination {
            url: ::url::Url::parse("https://safe.example/resource?q=1").unwrap(),
            address,
        };
        let options = FetchOptions::default();
        let response = tokio::time::timeout(
            Duration::from_secs(5),
            transport.send(&admitted, &options, Instant::now() + Duration::from_secs(5)),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(response.status, StatusCode::OK);
        assert_eq!(response.body, b"ok");
        tokio::time::timeout(Duration::from_secs(5), server)
            .await
            .unwrap()
            .unwrap();
    }
    #[tokio::test]
    async fn direct_transport_rejects_presented_untrusted_certificate() {
        let certificate = rustls::pki_types::CertificateDer::from(decode(CERT_HEX));
        let key = rustls::pki_types::PrivatePkcs8KeyDer::from(decode(KEY_HEX));
        let config = rustls::ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(vec![certificate], key.into())
            .unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            tokio_rustls::TlsAcceptor::from(Arc::new(config))
                .accept(socket)
                .await
                .err()
                .unwrap()
        });
        let admitted = AdmittedDestination {
            url: ::url::Url::parse("https://safe.example/").unwrap(),
            address,
        };
        let options = FetchOptions::default();
        let result = tokio::time::timeout(
            Duration::from_secs(5),
            DirectTransport::default().send(
                &admitted,
                &options,
                Instant::now() + Duration::from_secs(5),
            ),
        )
        .await
        .unwrap();
        assert!(matches!(result, Err(FetchError::Tls)));
        let error = tokio::time::timeout(Duration::from_secs(5), server)
            .await
            .unwrap()
            .unwrap();
        assert!(
            matches!(
                error
                    .get_ref()
                    .and_then(|error| error.downcast_ref::<rustls::Error>()),
                Some(rustls::Error::AlertReceived(
                    rustls::AlertDescription::UnknownCA
                ))
            ),
            "unexpected server error: {error:?}"
        );
    }
}
