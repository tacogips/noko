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
    assert_eq!(budget.bytes_remaining, 9);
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

fn trusted_fixture_tls() -> (DirectTransport, tokio_rustls::TlsAcceptor) {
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
    let client_config = rustls::ClientConfig::builder_with_details(provider, Arc::new(FixtureTime))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(roots)
        .with_no_client_auth();
    let transport = DirectTransport {
        config: Some(Arc::new(client_config)),
    };
    (
        transport,
        tokio_rustls::TlsAcceptor::from(Arc::new(server_config)),
    )
}

#[tokio::test]
async fn trusted_tls_authenticates_original_host_and_preserves_sni_and_host() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (transport, acceptor) = trusted_fixture_tls();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let mut tls = acceptor.accept(socket).await.unwrap();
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

mod exa;
mod host;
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

struct RecordingResolver(Arc<Mutex<Vec<String>>>);
impl Resolver for RecordingResolver {
    fn lookup(
        &self,
        host: String,
    ) -> Pin<Box<dyn Future<Output = io::Result<Vec<IpAddr>>> + Send>> {
        self.0.lock().unwrap().push(host);
        Box::pin(async { Ok(vec!["8.8.8.8".parse().unwrap()]) })
    }
}
#[tokio::test]
async fn guarded_hop_reserves_without_sending_and_consumes_once() {
    let admissions = Arc::new(Mutex::new(Vec::new()));
    let fetcher = Fetcher::new(ResolverService::new(RecordingResolver(Arc::clone(
        &admissions,
    ))));
    let transport = mock(vec![(302, Some("https://other.example/next")), (200, None)]);
    let options = FetchOptions::default();
    let cancel = CancellationToken::new();
    let mut session = HopSession::new(&fetcher, &options, &cancel).unwrap();
    let mut budget = FetchBudget {
        requests_remaining: 2,
        bytes_remaining: 10,
    };
    let hop = session
        .start_with(
            "https://safe.example/start#fragment",
            &transport,
            Some(&mut budget),
        )
        .await
        .unwrap();
    let GuardedHop::Redirect {
        response,
        continuation,
    } = hop
    else {
        panic!("expected redirect")
    };
    assert_eq!(response.url, "https://safe.example/start#fragment");
    assert!(response.body.is_empty());
    assert_eq!(
        continuation.url().as_str(),
        "https://other.example/next#fragment"
    );
    assert_eq!(
        *admissions.lock().unwrap(),
        ["safe.example", "other.example"]
    );
    assert_eq!(transport.seen.lock().unwrap().len(), 1);
    assert_eq!(budget.requests_remaining, 0);
    assert_eq!(budget.bytes_remaining, 10);
    let hop = session
        .continue_with(continuation, &transport, Some(&mut budget))
        .await
        .unwrap();
    assert!(matches!(hop, GuardedHop::Terminal(_)));
    assert_eq!(transport.seen.lock().unwrap().len(), 2);
    assert_eq!(
        *admissions.lock().unwrap(),
        ["safe.example", "other.example"]
    );
    assert_eq!(budget.requests_remaining, 0);
    assert_eq!(budget.bytes_remaining, 9);
}

#[tokio::test]
async fn one_comma_bearing_location_resolves_as_a_relative_path() {
    let admissions = Arc::new(Mutex::new(Vec::new()));
    let fetcher = Fetcher::new(ResolverService::new(RecordingResolver(Arc::clone(
        &admissions,
    ))));
    let transport = mock(vec![(302, Some("/page,2")), (200, None)]);
    let mut budget = FetchBudget {
        requests_remaining: 2,
        bytes_remaining: 10,
    };
    let response = fetcher
        .fetch_with_budget(
            "https://safe.example/start#fragment",
            &FetchOptions::default(),
            &CancellationToken::new(),
            &transport,
            Some(&mut budget),
        )
        .await
        .unwrap();

    assert_eq!(response.status, 200);
    assert_eq!(response.url, "https://safe.example/page,2#fragment");
    assert_eq!(response.body, [42]);
    let address = "8.8.8.8:443".parse().unwrap();
    assert_eq!(
        *transport.seen.lock().unwrap(),
        [
            ("https://safe.example/start#fragment".into(), address),
            ("https://safe.example/page,2#fragment".into(), address),
        ]
    );
    assert_eq!(
        *admissions.lock().unwrap(),
        ["safe.example", "safe.example"]
    );
    assert_eq!(budget.requests_remaining, 0);
    assert_eq!(budget.bytes_remaining, 9);
}

struct DuplicateLocation;
impl Transport for DuplicateLocation {
    fn send<'a>(
        &'a self,
        _: &'a AdmittedDestination,
        _: &'a FetchOptions<'a>,
        _: Instant,
    ) -> Pin<Box<dyn Future<Output = Result<HopResponse, FetchError>> + Send + 'a>> {
        Box::pin(async {
            let mut headers = hyper::HeaderMap::new();
            headers.append(header::LOCATION, "/one".parse().unwrap());
            headers.append(header::LOCATION, "/two".parse().unwrap());
            Ok(HopResponse {
                status: StatusCode::FOUND,
                headers,
                body: Vec::new(),
            })
        })
    }
}
#[tokio::test]
async fn guarded_hop_rejects_duplicate_location_and_cancelled_continuation() {
    let fetcher = fetcher();
    let options = FetchOptions::default();
    let cancel = CancellationToken::new();
    let mut session = HopSession::new(&fetcher, &options, &cancel).unwrap();
    let mut budget = FetchBudget {
        requests_remaining: 3,
        bytes_remaining: 10,
    };
    assert!(matches!(
        session
            .start_with(
                "https://safe.example/",
                &DuplicateLocation,
                Some(&mut budget)
            )
            .await,
        Err(FetchError::InvalidRedirect)
    ));
    assert_eq!(budget.requests_remaining, 2);
    let transport = mock(vec![(302, Some("/next"))]);
    let mut session = HopSession::new(&fetcher, &options, &cancel).unwrap();
    let GuardedHop::Redirect { continuation, .. } = session
        .start_with("https://safe.example/", &transport, Some(&mut budget))
        .await
        .unwrap()
    else {
        panic!("expected redirect")
    };
    cancel.cancel();
    assert!(matches!(
        session
            .continue_with(continuation, &transport, Some(&mut budget))
            .await,
        Err(FetchError::Cancelled)
    ));
    assert_eq!(transport.seen.lock().unwrap().len(), 1);
    assert_eq!(budget.requests_remaining, 0);
}

#[tokio::test]
async fn pattern_checks_original_and_normalized_spelling_before_initial_dns() {
    let admissions = Arc::new(Mutex::new(Vec::new()));
    let fetcher = Fetcher::new(ResolverService::new(RecordingResolver(Arc::clone(
        &admissions,
    ))));
    let cancel = CancellationToken::new();
    let url = "https://SAFE.example:443/a/../ok";
    let normalized_pattern = r"https://safe\.example/ok";
    let raw_pattern = r"https://SAFE\.example:443/a/\.\./ok";
    let denied = mock(vec![]);
    for pattern in [normalized_pattern, raw_pattern] {
        let options = FetchOptions {
            allowed_url_pattern: Some(pattern),
            ..FetchOptions::default()
        };
        let mut budget = FetchBudget {
            requests_remaining: 1,
            bytes_remaining: 10,
        };
        assert!(matches!(
            fetcher
                .fetch_with_budget(url, &options, &cancel, &denied, Some(&mut budget))
                .await,
            Err(FetchError::PatternMismatch)
        ));
        assert_eq!(budget.requests_remaining, 0);
        assert_eq!(budget.bytes_remaining, 10);
    }
    assert!(admissions.lock().unwrap().is_empty());
    assert!(denied.seen.lock().unwrap().is_empty());

    let allowed = mock(vec![(200, None)]);
    let response = fetcher
        .fetch_with_budget(
            "https://safe.example/ok",
            &FetchOptions {
                allowed_url_pattern: Some(normalized_pattern),
                ..FetchOptions::default()
            },
            &cancel,
            &allowed,
            None,
        )
        .await
        .unwrap();
    assert_eq!(response.url, "https://safe.example/ok");
    assert_eq!(*admissions.lock().unwrap(), ["safe.example"]);
    assert_eq!(allowed.seen.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn redirect_pattern_preserves_absolute_spelling_and_resolves_relative_locations() {
    let admissions = Arc::new(Mutex::new(Vec::new()));
    let fetcher = Fetcher::new(ResolverService::new(RecordingResolver(Arc::clone(
        &admissions,
    ))));
    let cancel = CancellationToken::new();
    let opts = FetchOptions {
        allowed_url_pattern: Some(r"https://safe\.example/(?:start|next)#(?:fragment|explicit)"),
        ..FetchOptions::default()
    };
    let start = "https://safe.example/start#fragment";
    for location in [
        "https://SAFE.example:443/old/../next",
        "//SAFE.example:443/old/../next",
    ] {
        admissions.lock().unwrap().clear();
        let denied = mock(vec![(302, Some(location))]);
        let mut budget = FetchBudget {
            requests_remaining: 2,
            bytes_remaining: 10,
        };
        assert!(matches!(
            fetcher
                .fetch_with_budget(start, &opts, &cancel, &denied, Some(&mut budget))
                .await,
            Err(FetchError::PatternMismatch)
        ));
        assert_eq!(*admissions.lock().unwrap(), ["safe.example"]);
        assert_eq!(denied.seen.lock().unwrap().len(), 1);
        assert_eq!(budget.requests_remaining, 0);
        assert_eq!(budget.bytes_remaining, 10);
    }

    for (location, final_fragment) in [
        ("https://safe.example/next", "fragment"),
        ("//safe.example/next", "fragment"),
        ("old/../next", "fragment"),
        ("old/../next#explicit", "explicit"),
    ] {
        admissions.lock().unwrap().clear();
        let allowed = mock(vec![(302, Some(location)), (200, None)]);
        let mut budget = FetchBudget {
            requests_remaining: 2,
            bytes_remaining: 10,
        };
        let response = fetcher
            .fetch_with_budget(start, &opts, &cancel, &allowed, Some(&mut budget))
            .await
            .unwrap();
        assert_eq!(
            response.url,
            format!("https://safe.example/next#{final_fragment}"),
        );
        assert_eq!(
            *admissions.lock().unwrap(),
            ["safe.example", "safe.example"]
        );
        assert_eq!(allowed.seen.lock().unwrap().len(), 2);
        assert_eq!(budget.requests_remaining, 0);
        assert_eq!(budget.bytes_remaining, 9);
    }
}
