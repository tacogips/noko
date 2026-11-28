use bytes::Bytes;
use http::{
    HeaderMap, HeaderValue, Response, StatusCode,
    header::{AUTHORIZATION, RETRY_AFTER},
};
use http_body_util::Full;
use noko_httpx::*;
use proptest::prelude::*;
use std::{net::IpAddr, time::Duration};
use url::Url;

#[test]
fn redirect_authority_and_hop_limits() {
    let origin = Url::parse("https://EXAMPLE.test").unwrap();
    let target = Url::parse("https://example.test:8443/").unwrap();
    let mut headers = HeaderMap::new();
    headers.insert(AUTHORIZATION, HeaderValue::from_static("secret"));
    for name in ["proxy-authorization", "cookie", "x-sensitive"] {
        headers.insert(name, HeaderValue::from_static("secret"));
    }
    let mut request = RedirectRequest {
        origin: &origin,
        target: &target,
        status: StatusCode::FOUND,
        carries_body: false,
        hop_count: 0,
        headers: &headers,
    };
    let rules = RedirectRules {
        keep_credentials_on_same_host: true,
        sensitive_headers: vec![http::header::HeaderName::from_static("x-sensitive")],
        max_redirects: 11,
        ..Default::default()
    };
    match evaluate_redirect(&RedirectPolicy::Follow(rules.clone()), &request) {
        RedirectDecision::Follow(h) => {
            for name in [
                "authorization",
                "proxy-authorization",
                "cookie",
                "x-sensitive",
            ] {
                assert!(!h.contains_key(name), "{name} leaked across ports");
            }
        }
        _ => panic!("should follow"),
    }
    for host in ["example.test", "example.test:443"] {
        assert!(matches!(
            evaluate_redirect(&RedirectPolicy::AllowHosts(vec![host.into()]), &request),
            RedirectDecision::Refuse(_)
        ));
    }
    assert!(matches!(
        evaluate_redirect(&RedirectPolicy::AllowHosts(vec![]), &request),
        RedirectDecision::Refuse(_)
    ));
    request.hop_count = 10;
    assert!(matches!(
        evaluate_redirect(&RedirectPolicy::Follow(rules.clone()), &request),
        RedirectDecision::Follow(_)
    ));
    request.hop_count = 11;
    assert!(matches!(
        evaluate_redirect(&RedirectPolicy::Follow(rules), &request),
        RedirectDecision::Refuse(_)
    ));
    request.hop_count = 10;
    assert!(matches!(
        evaluate_redirect(&RedirectPolicy::Follow(RedirectRules::default()), &request),
        RedirectDecision::Refuse(_)
    ));
    request.hop_count = 0;
    request.carries_body = true;
    request.status = StatusCode::TEMPORARY_REDIRECT;
    assert!(matches!(
        evaluate_redirect(
            &RedirectPolicy::AllowHosts(vec!["example.test:8443".into()]),
            &request
        ),
        RedirectDecision::Refuse(RedirectRefusalReason::BodyReplay)
    ));
}
#[test]
fn public_ip_filter_examples() {
    let guard = PublicIpGuard;
    for s in [
        "127.0.0.1",
        "10.0.0.1",
        "169.254.169.254",
        "100.64.0.1",
        "::1",
        "fc00::1",
        "fe80::1",
        "::ffff:127.0.0.1",
    ] {
        assert!(
            guard.validate_ip(s.parse::<IpAddr>().unwrap()).is_err(),
            "{s}"
        );
    }
    for s in ["93.184.216.34", "2606:2800:220:1::1"] {
        assert!(guard.validate_ip(s.parse().unwrap()).is_ok(), "{s}");
    }
}

#[test]
fn public_ip_filter_reserved_and_global_boundaries() {
    let guard = PublicIpGuard;
    for s in [
        "64:ff9b::127.0.0.1",
        "64:ff9b::169.254.169.254",
        "::127.0.0.1",
        "::ffff:0:127.0.0.1",
        "fec0::1",
        "2002:7f00:0001::1",
        "2001::1",
        "100::1",
        "192.0.0.1",
        "192.0.2.1",
    ] {
        assert!(guard.validate_ip(s.parse().unwrap()).is_err(), "{s}");
    }
    for s in [
        "192.0.78.24",
        "192.0.0.9",
        "192.0.0.10",
        "93.184.216.34",
        "2606:2800:220:1::1",
    ] {
        assert!(guard.validate_ip(s.parse().unwrap()).is_ok(), "{s}");
    }
}

#[test]
fn malformed_allowlist_entries_do_not_match() {
    let origin = Url::parse("https://example.test/").unwrap();
    let headers = HeaderMap::new();
    let request = RedirectRequest {
        origin: &origin,
        target: &origin,
        status: StatusCode::FOUND,
        carries_body: false,
        hop_count: 0,
        headers: &headers,
    };
    for entry in ["example.test:", "example.test\\path", "example.test\t"] {
        assert!(
            matches!(
                evaluate_redirect(&RedirectPolicy::AllowHosts(vec![entry.into()]), &request),
                RedirectDecision::Refuse(_)
            ),
            "{entry:?}"
        );
    }
}
#[test]
fn retry_after_clamps_or_rejects() {
    let mut headers = HeaderMap::new();
    headers.insert(RETRY_AFTER, HeaderValue::from_static("20"));
    let now = chrono::Utc::now();
    assert_eq!(
        parse_retry_after(
            &headers,
            now,
            Duration::from_secs(10),
            RetryAfterAbove::RejectAbove
        ),
        None
    );
    assert_eq!(
        parse_retry_after(
            &headers,
            now,
            Duration::from_secs(10),
            RetryAfterAbove::ClampAbove
        ),
        Some(Duration::from_secs(10))
    );
}
#[tokio::test]
async fn bounded_body_examples() {
    assert_eq!(
        read_body(Response::new(Full::new(Bytes::from_static(b"abc"))), 3)
            .await
            .unwrap(),
        b"abc"
    );
    assert!(matches!(
        read_body(Response::new(Full::new(Bytes::from_static(b"abcd"))), 3).await,
        Err(HttpxError::BodyTooLarge { limit: 3 })
    ));
    assert_eq!(
        read_body_prefix(Response::new(Full::new(Bytes::from_static(b"abcd"))), 3)
            .await
            .unwrap(),
        (b"abc".to_vec(), true)
    );
}
proptest! {
    #[test]
    fn dispatch_invariant(
        events in proptest::collection::vec(0u8..16, 0..100),
        observer_attached in any::<bool>(), pre_canceled in any::<bool>(), https in any::<bool>(),
        err in proptest::option::of((any::<bool>(), any::<bool>()))
    ) {
        let err = err.map(|(is_context, is_dns)| ErrInfo { is_context, is_dns });
        let mut t = DispatchTracker { observer_attached, pre_canceled, https, ..Default::default() };
        let mut prior = t.classify(None, err).stage;
        for n in events {
            let e = match n {
                0 => Event::AttemptStart, 1 => Event::DnsStart,
                2 => Event::DnsDone(false), 3 => Event::DnsDone(true),
                4 => Event::ConnectStart, 5 => Event::ConnectDone(false),
                6 => Event::ConnectDone(true), 7 => Event::TlsStart,
                8 => Event::TlsFailed, 9 => Event::TlsDone,
                10 => Event::ConnHandedOver(false), 11 => Event::ConnHandedOver(true),
                12 => Event::WroteHeaders, 13 => Event::WroteRequest(false),
                14 => Event::WroteRequest(true), _ => Event::GotFirstResponseByte,
            };
            t.step(e);
            let f = t.classify(None, err);
            if !t.pre_canceled { prop_assert!(f.stage >= prior); }
            prop_assert!(f.stage >= f.last_stage);
            prop_assert_eq!(f.outcome() == Outcome::NotDispatched, !t.ever_handed_over && (t.pre_canceled || (t.observer_attached && t.pre_handoff_failure_observed && f.stage <= Stage::Tls)));
            if f.outcome() != Outcome::NotDispatched {
                prop_assert_ne!(f.write_retry_decision(true), WriteRetryDecision::Retry);
            }
            prior = f.stage;
        }
    }
}

#[test]
fn dispatch_positive_evidence_and_handover() {
    let mut successful = DispatchTracker {
        observer_attached: true,
        ..Default::default()
    };
    successful.step(Event::DnsDone(true));
    successful.step(Event::ConnectDone(true));
    assert_eq!(successful.outcome(None, None), Outcome::Unknown);
    let mut t = DispatchTracker {
        observer_attached: true,
        ..Default::default()
    };
    t.step(Event::ConnectDone(false));
    assert_eq!(t.outcome(None, None), Outcome::NotDispatched);
    assert_eq!(
        t.write_retry_decision(None, None, true),
        WriteRetryDecision::Retry
    );
    t.step(Event::AttemptStart);
    assert_eq!(t.outcome(None, None), Outcome::Unknown);
    t.step(Event::TlsFailed);
    assert_eq!(t.outcome(None, None), Outcome::NotDispatched);
    t.step(Event::ConnHandedOver(true));
    assert_eq!(t.outcome(None, None), Outcome::Unknown);
    assert_eq!(
        t.write_retry_decision(None, None, true),
        WriteRetryDecision::Unknown
    );
    t.step(Event::AttemptStart);
    t.step(Event::ConnectDone(false));
    assert_eq!(t.outcome(None, None), Outcome::Unknown);
    let t = DispatchTracker {
        pre_canceled: true,
        ..Default::default()
    };
    assert_eq!(t.outcome(None, None), Outcome::NotDispatched);
    assert_eq!(
        DispatchTracker::default().outcome(None, None),
        Outcome::Unknown
    );
}

#[test]
fn redirect_rejects_insecure_and_userinfo_targets() {
    let origin = Url::parse("https://example.test/").unwrap();
    let headers = HeaderMap::new();
    for (target, expected) in [
        ("http://example.test/", RedirectRefusalReason::Insecure),
        (
            "https://user:pass@example.test/",
            RedirectRefusalReason::UserInfo,
        ),
    ] {
        let target = Url::parse(target).unwrap();
        let request = RedirectRequest {
            origin: &origin,
            target: &target,
            status: StatusCode::FOUND,
            carries_body: false,
            hop_count: 0,
            headers: &headers,
        };
        for policy in [
            RedirectPolicy::Follow(RedirectRules::default()),
            RedirectPolicy::AllowHosts(vec!["example.test".into()]),
        ] {
            match evaluate_redirect(&policy, &request) {
                RedirectDecision::Refuse(reason) => assert_eq!(reason, expected),
                RedirectDecision::Follow(_) => panic!("unsafe target followed"),
            }
        }
    }
}
#[tokio::test]
async fn live_loopback_is_blocked_before_dial() {
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    use tokio::net::TcpListener;
    use tokio_util::sync::CancellationToken;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let hits = Arc::new(AtomicUsize::new(0));
    let seen = hits.clone();
    let task = tokio::spawn(async move {
        if listener.accept().await.is_ok() {
            seen.fetch_add(1, Ordering::SeqCst);
        }
    });
    let client = HttpxClient::new(ClientOptions {
        ip_guard: Some(Arc::new(PublicIpGuard)),
        ..Default::default()
    });
    let result = client
        .execute(
            http::Request::get(format!("http://{addr}/"))
                .body(Bytes::new())
                .unwrap(),
            &CancellationToken::new(),
        )
        .await;
    assert!(matches!(result, Err(HttpxError::SsrfBlocked { .. })));
    tokio::task::yield_now().await;
    assert_eq!(hits.load(Ordering::SeqCst), 0);
    task.abort();
    let _ = task.await;
}
#[tokio::test]
async fn set_cookie_is_not_replayed() {
    use tokio_util::sync::CancellationToken;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{header_exists, method, path},
    };
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/first"))
        .respond_with(ResponseTemplate::new(200).insert_header("set-cookie", "secret=value"))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/second"))
        .and(header_exists("cookie"))
        .respond_with(ResponseTemplate::new(500))
        .expect(0)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/second"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;
    let client = HttpxClient::new(ClientOptions::default());
    let token = CancellationToken::new();
    for route in ["first", "second"] {
        let req = http::Request::get(format!("{}/{route}", server.uri()))
            .body(Bytes::new())
            .unwrap();
        let response = client.execute(req, &token).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
    }
}

#[tokio::test]
async fn cancellation_classifies_before_admission_and_after_handover() {
    use tokio::{io::AsyncReadExt, net::TcpListener, sync::oneshot};
    use tokio_util::sync::CancellationToken;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let token = CancellationToken::new();
    token.cancel();
    let client = HttpxClient::new(ClientOptions::default());
    let request = http::Request::get(format!("http://{addr}/"))
        .body(Bytes::new())
        .unwrap();
    let Err(HttpxError::Transport { failure, .. }) = client.execute(request, &token).await else {
        panic!("expected pre-admission cancellation")
    };
    assert_eq!(failure.outcome(), Outcome::NotDispatched);
    assert_eq!(
        failure.write_retry_decision(false),
        WriteRetryDecision::Stop
    );
    assert!(
        tokio::time::timeout(Duration::from_millis(20), listener.accept())
            .await
            .is_err()
    );
    let (tx, rx) = oneshot::channel();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut buf = [0; 1024];
        assert!(stream.read(&mut buf).await.unwrap() > 0);
        let _ = tx.send(());
        tokio::time::sleep(Duration::from_secs(2)).await;
    });
    let token = CancellationToken::new();
    let c = token.clone();
    let task = tokio::spawn(async move {
        let request = http::Request::get(format!("http://{addr}/"))
            .body(Bytes::new())
            .unwrap();
        client.execute(request, &c).await
    });
    rx.await.unwrap();
    token.cancel();
    let Err(HttpxError::Transport { failure, .. }) = task.await.unwrap() else {
        panic!("expected post-handover cancellation")
    };
    assert_eq!(failure.outcome(), Outcome::Unknown);
    assert_eq!(
        failure.write_retry_decision(true),
        WriteRetryDecision::Unknown
    );
    server.abort();
    let _ = server.await;
}
#[test]
fn write_retry_order_matches_formal_model() {
    let no = DispatchFailure {
        stage: Stage::None,
        last_stage: Stage::None,
        bytes_written: false,
        reused_conn: false,
        status: None,
    };
    assert_eq!(no.write_retry_decision(true), WriteRetryDecision::Retry);
    assert_eq!(no.write_retry_decision(false), WriteRetryDecision::Stop);
    let response = DispatchFailure {
        status: Some(400),
        stage: Stage::Response,
        ..no
    };
    assert_eq!(response.outcome(), Outcome::Rejected);
    assert_eq!(
        response.write_retry_decision(true),
        WriteRetryDecision::Stop
    );
    let sent = DispatchFailure {
        bytes_written: true,
        ..response
    };
    assert_eq!(sent.write_retry_decision(true), WriteRetryDecision::Unknown);
}

#[tokio::test]
async fn observed_connect_and_tls_failures_and_dropped_response() {
    use tokio::{io::AsyncReadExt, net::TcpListener};
    use tokio_util::sync::CancellationToken;
    let client = HttpxClient::new(ClientOptions::default());
    let token = CancellationToken::new();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    drop(listener);
    let req = http::Request::get(format!("http://{addr}/"))
        .body(Bytes::new())
        .unwrap();
    let Err(HttpxError::Transport { failure, .. }) = client.execute(req, &token).await else {
        panic!("expected connect failure")
    };
    assert_eq!(failure.outcome(), Outcome::NotDispatched);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        drop(stream);
    });
    let req = http::Request::get(format!("https://{addr}/"))
        .body(Bytes::new())
        .unwrap();
    let Err(HttpxError::Transport { failure, .. }) = client.execute(req, &token).await else {
        panic!("expected TLS failure")
    };
    assert_eq!(failure.outcome(), Outcome::NotDispatched);
    server.await.unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut buf = [0; 1024];
        assert!(stream.read(&mut buf).await.unwrap() > 0);
    });
    let req = http::Request::get(format!("http://{addr}/"))
        .body(Bytes::new())
        .unwrap();
    let Err(HttpxError::Transport { failure, .. }) = client.execute(req, &token).await else {
        panic!("expected dropped response")
    };
    assert_eq!(failure.outcome(), Outcome::Unknown);
    assert_eq!(
        failure.write_retry_decision(true),
        WriteRetryDecision::Unknown
    );
    server.await.unwrap();
}
#[test]
fn retry_after_date_and_invalid() {
    let mut headers = HeaderMap::new();
    let now = chrono::DateTime::parse_from_rfc2822("Sun, 06 Nov 1994 08:49:37 GMT")
        .unwrap()
        .with_timezone(&chrono::Utc);
    headers.insert(
        RETRY_AFTER,
        HeaderValue::from_static("Sun, 06 Nov 1994 08:49:40 GMT"),
    );
    assert_eq!(
        parse_retry_after(
            &headers,
            now,
            Duration::from_secs(10),
            RetryAfterAbove::RejectAbove
        ),
        Some(Duration::from_secs(3))
    );
    headers.insert(
        RETRY_AFTER,
        HeaderValue::from_static("Sun, 06 Nov 1994 08:49:00 GMT"),
    );
    assert_eq!(
        parse_retry_after(
            &headers,
            now,
            Duration::from_secs(10),
            RetryAfterAbove::RejectAbove
        ),
        Some(Duration::ZERO)
    );
    headers.insert(RETRY_AFTER, HeaderValue::from_static("-1"));
    assert_eq!(
        parse_retry_after(
            &headers,
            now,
            Duration::from_secs(10),
            RetryAfterAbove::RejectAbove
        ),
        None
    );
}

#[test]
fn same_effective_origin_keeps_credentials_and_allow_hosts_has_fixed_limit() {
    let origin = Url::parse("https://example.test/").unwrap();
    let target = Url::parse("https://example.test:443/next").unwrap();
    let mut headers = HeaderMap::new();
    headers.insert(AUTHORIZATION, HeaderValue::from_static("secret"));
    for name in ["proxy-authorization", "cookie", "x-sensitive"] {
        headers.insert(name, HeaderValue::from_static("secret"));
    }
    let rules = RedirectRules {
        keep_credentials_on_same_host: true,
        sensitive_headers: vec![http::header::HeaderName::from_static("x-sensitive")],
        ..Default::default()
    };
    let mut request = RedirectRequest {
        origin: &origin,
        target: &target,
        status: StatusCode::FOUND,
        carries_body: false,
        hop_count: 0,
        headers: &headers,
    };
    let RedirectDecision::Follow(result) =
        evaluate_redirect(&RedirectPolicy::Follow(rules), &request)
    else {
        panic!("expected follow")
    };
    assert_eq!(result.get(AUTHORIZATION), headers.get(AUTHORIZATION));
    for name in ["proxy-authorization", "cookie", "x-sensitive"] {
        assert_eq!(result.get(name), headers.get(name));
    }
    request.hop_count = 10;
    assert!(matches!(
        evaluate_redirect(
            &RedirectPolicy::AllowHosts(vec!["example.test".into()]),
            &request
        ),
        RedirectDecision::Refuse(RedirectRefusalReason::HopLimit)
    ));
}
#[tokio::test]
async fn default_redirect_returns_response_without_following() {
    use tokio_util::sync::CancellationToken;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/source"))
        .respond_with(ResponseTemplate::new(302).insert_header("location", "/target"))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/target"))
        .respond_with(ResponseTemplate::new(200))
        .expect(0)
        .mount(&server)
        .await;
    let req = http::Request::get(format!("{}/source", server.uri()))
        .body(Bytes::new())
        .unwrap();
    let response = HttpxClient::new(ClientOptions::default())
        .execute(req, &CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::FOUND);
}

#[tokio::test]
async fn redirect_rejects_explicit_empty_userinfo() {
    use tokio_util::sync::CancellationToken;
    use wiremock::{Mock, MockServer, ResponseTemplate};
    let server = MockServer::start().await;
    Mock::given(wiremock::matchers::method("GET"))
        .respond_with(
            ResponseTemplate::new(302).insert_header("location", "https://@example.test/"),
        )
        .mount(&server)
        .await;
    let client = HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::Follow(RedirectRules::default()),
        ..Default::default()
    });
    let request = http::Request::get(server.uri()).body(Bytes::new()).unwrap();
    assert!(matches!(
        client.execute(request, &CancellationToken::new()).await,
        Err(HttpxError::RedirectRefused {
            reason: RedirectRefusalReason::UserInfo
        })
    ));
}

#[test]
fn retry_after_numeric_overflow_obeys_policy() {
    let mut headers = HeaderMap::new();
    headers.insert(
        RETRY_AFTER,
        HeaderValue::from_static("18446744073709551616"),
    );
    let now = chrono::Utc::now();
    let max = Duration::from_secs(10);
    assert_eq!(
        parse_retry_after(&headers, now, max, RetryAfterAbove::RejectAbove),
        None
    );
    assert_eq!(
        parse_retry_after(&headers, now, max, RetryAfterAbove::ClampAbove),
        Some(max)
    );
}

#[tokio::test]
async fn prefix_reader_does_not_wait_after_limit_is_exceeded() {
    use hyper::body::{Body, Frame};
    use std::{
        convert::Infallible,
        pin::Pin,
        task::{Context, Poll},
    };
    struct PendingAfterFrame(bool);
    impl Body for PendingAfterFrame {
        type Data = Bytes;
        type Error = Infallible;
        fn poll_frame(
            mut self: Pin<&mut Self>,
            _: &mut Context<'_>,
        ) -> Poll<Option<Result<Frame<Bytes>, Infallible>>> {
            if self.0 {
                Poll::Pending
            } else {
                self.0 = true;
                Poll::Ready(Some(Ok(Frame::data(Bytes::from_static(b"abcd")))))
            }
        }
    }
    let result = tokio::time::timeout(
        Duration::from_secs(1),
        read_body_prefix(Response::new(PendingAfterFrame(false)), 3),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(result, (b"abc".to_vec(), true));
}
