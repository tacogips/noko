use bytes::Bytes;
use http::{Request, Response, StatusCode, header::LOCATION};
use http_body_util::Full;
use hyper_util::rt::TokioIo;
use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, HttpxError, RedirectPolicy, RedirectRefusalReason,
    RedirectRules,
};
use std::{
    convert::Infallible,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::{net::TcpListener, task::JoinHandle};
use tokio_rustls::TlsAcceptor;
use tokio_util::sync::CancellationToken;

async fn server(
    status: StatusCode,
    target: Option<String>,
    acceptor: TlsAcceptor,
    hits: Arc<AtomicUsize>,
) -> (u16, JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let task = tokio::spawn(async move {
        loop {
            let Ok((socket, _)) = listener.accept().await else {
                break;
            };
            hits.fetch_add(1, Ordering::SeqCst);
            let acceptor = acceptor.clone();
            let target = target.clone();
            tokio::spawn(async move {
                let Ok(stream) = acceptor.accept(socket).await else {
                    return;
                };
                let service = hyper::service::service_fn(move |_req| {
                    let target = target.clone();
                    async move {
                        let mut response = Response::builder().status(status);
                        if let Some(target) = target {
                            response = response.header(LOCATION, target);
                        }
                        Ok::<_, Infallible>(response.body(Full::new(Bytes::new())).unwrap())
                    }
                });
                let _ = hyper::server::conn::http1::Builder::new()
                    .serve_connection(TokioIo::new(stream), service)
                    .await;
            });
        }
    });
    (port, task)
}
#[tokio::test]
async fn tls_307_and_308_refuse_body_replay_before_target_dial() {
    let generated = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let cert = generated.cert.der().clone();
    let key = rustls_pki_types::PrivatePkcs8KeyDer::from(generated.key_pair.serialize_der());
    let server_config = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(vec![cert.clone()], key.into())
        .unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert).unwrap();
    let client_config = rustls::ClientConfig::builder()
        .with_root_certificates(roots)
        .with_no_client_auth();
    let acceptor = TlsAcceptor::from(Arc::new(server_config));
    for status in [
        StatusCode::TEMPORARY_REDIRECT,
        StatusCode::PERMANENT_REDIRECT,
    ] {
        let target_hits = Arc::new(AtomicUsize::new(0));
        let (target_port, target_task) =
            server(StatusCode::OK, None, acceptor.clone(), target_hits.clone()).await;
        let origin_hits = Arc::new(AtomicUsize::new(0));
        let (origin_port, origin_task) = server(
            status,
            Some(format!("https://localhost:{target_port}/target")),
            acceptor.clone(),
            origin_hits.clone(),
        )
        .await;
        let client = HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::allow_hosts(vec![format!("localhost:{target_port}")]),
            tls_config: Some(Arc::new(client_config.clone())),
            timeout: Some(Duration::from_secs(5)),
            ..Default::default()
        });
        let request = Request::post(format!("https://localhost:{origin_port}/origin"))
            .body(Bytes::from_static(b"payload"))
            .unwrap();
        let result = client.execute(request, &CancellationToken::new()).await;
        assert!(
            matches!(
                result,
                Err(HttpxError::RedirectRefused {
                    reason: RedirectRefusalReason::BodyReplay
                })
            ),
            "{result:?}"
        );
        assert_eq!(origin_hits.load(Ordering::SeqCst), 1);
        assert_eq!(target_hits.load(Ordering::SeqCst), 0);
        origin_task.abort();
        target_task.abort();
        let _ = origin_task.await;
        let _ = target_task.await;
    }
}

#[tokio::test]
async fn tls_302_allowlist_refusal_and_cross_port_follow() {
    use http::{HeaderMap, header::HeaderName};
    use tokio::sync::mpsc;

    let generated = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let cert = generated.cert.der().clone();
    let key = rustls_pki_types::PrivatePkcs8KeyDer::from(generated.key_pair.serialize_der());
    let server_config = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(vec![cert.clone()], key.into())
        .unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert).unwrap();
    let client_config = Arc::new(
        rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth(),
    );
    let acceptor = TlsAcceptor::from(Arc::new(server_config));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target_port = listener.local_addr().unwrap().port();
    assert_ne!(target_port, 443);
    let target_hits = Arc::new(AtomicUsize::new(0));
    let seen = target_hits.clone();
    let (tx, mut rx) = mpsc::unbounded_channel::<HeaderMap>();
    let target_acceptor = acceptor.clone();
    let target_task = tokio::spawn(async move {
        while let Ok((socket, _)) = listener.accept().await {
            let acceptor = target_acceptor.clone();
            let seen = seen.clone();
            let tx = tx.clone();
            tokio::spawn(async move {
                let Ok(stream) = acceptor.accept(socket).await else {
                    return;
                };
                let service = hyper::service::service_fn(
                    move |request: hyper::Request<hyper::body::Incoming>| {
                        seen.fetch_add(1, Ordering::SeqCst);
                        let _ = tx.send(request.headers().clone());
                        async { Ok::<_, Infallible>(Response::new(Full::new(Bytes::new()))) }
                    },
                );
                let _ = hyper::server::conn::http1::Builder::new()
                    .serve_connection(TokioIo::new(stream), service)
                    .await;
            });
        }
    });
    let origin_hits = Arc::new(AtomicUsize::new(0));
    let (origin_port, origin_task) = server(
        StatusCode::FOUND,
        Some(format!("https://localhost:{target_port}/target")),
        acceptor,
        origin_hits.clone(),
    )
    .await;
    assert_ne!(origin_port, target_port);

    for hosts in [
        vec![],
        vec![format!("localhost:{origin_port}")],
        vec!["localhost".into()],
    ] {
        let client = HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::AllowHosts(hosts),
            tls_config: Some(client_config.clone()),
            timeout: Some(Duration::from_secs(5)),
            ..Default::default()
        });
        let request = Request::get(format!("https://localhost:{origin_port}/source"))
            .body(Bytes::new())
            .unwrap();
        assert!(matches!(
            client.execute(request, &CancellationToken::new()).await,
            Err(HttpxError::RedirectRefused {
                reason: RedirectRefusalReason::HostNotAllowed
            })
        ));
        assert_eq!(target_hits.load(Ordering::SeqCst), 0);
    }
    assert_eq!(origin_hits.load(Ordering::SeqCst), 3);

    for (rules, custom) in [
        (RedirectRules::default(), false),
        (
            RedirectRules {
                keep_credentials_on_same_host: true,
                sensitive_headers: vec![HeaderName::from_static("x-sensitive")],
                ..Default::default()
            },
            true,
        ),
    ] {
        let client = HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::Follow(rules),
            tls_config: Some(client_config.clone()),
            timeout: Some(Duration::from_secs(5)),
            ..Default::default()
        });
        let mut request = Request::get(format!("https://localhost:{origin_port}/source"))
            .header("authorization", "secret")
            .header("proxy-authorization", "secret")
            .header("cookie", "secret")
            .header("x-keep", "retained")
            .body(Bytes::new())
            .unwrap();
        if custom {
            request
                .headers_mut()
                .insert("x-sensitive", "secret".parse().unwrap());
        }
        let response = client
            .execute(request, &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let headers = tokio::time::timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            headers.get("host").unwrap(),
            format!("localhost:{target_port}").as_str()
        );
        assert_eq!(headers.get("x-keep").unwrap(), "retained");
        for name in [
            "authorization",
            "proxy-authorization",
            "cookie",
            "x-sensitive",
        ] {
            assert!(!headers.contains_key(name), "{name} was forwarded");
        }
    }
    assert_eq!(target_hits.load(Ordering::SeqCst), 2);
    origin_task.abort();
    target_task.abort();
    let _ = origin_task.await;
    let _ = target_task.await;
}

#[tokio::test]
async fn tls_redirect_status_and_method_replay_rules() {
    use http::{HeaderMap, Method};
    use http_body_util::BodyExt;
    use tokio::sync::mpsc;

    let generated = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let cert = generated.cert.der().clone();
    let key = rustls_pki_types::PrivatePkcs8KeyDer::from(generated.key_pair.serialize_der());
    let server_config = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(vec![cert.clone()], key.into())
        .unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert).unwrap();
    let client_config = Arc::new(
        rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth(),
    );
    let acceptor = TlsAcceptor::from(Arc::new(server_config));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target_port = listener.local_addr().unwrap().port();
    let (tx, mut rx) = mpsc::unbounded_channel::<(Method, HeaderMap, Bytes)>();
    let target_acceptor = acceptor.clone();
    let target_task = tokio::spawn(async move {
        while let Ok((socket, _)) = listener.accept().await {
            let acceptor = target_acceptor.clone();
            let tx = tx.clone();
            tokio::spawn(async move {
                let Ok(stream) = acceptor.accept(socket).await else {
                    return;
                };
                let service = hyper::service::service_fn(
                    move |req: hyper::Request<hyper::body::Incoming>| {
                        let tx = tx.clone();
                        async move {
                            let (parts, body) = req.into_parts();
                            let body = body.collect().await.unwrap().to_bytes();
                            let _ = tx.send((parts.method, parts.headers, body));
                            Ok::<_, Infallible>(Response::new(Full::new(Bytes::new())))
                        }
                    },
                );
                let _ = hyper::server::conn::http1::Builder::new()
                    .serve_connection(TokioIo::new(stream), service)
                    .await;
            });
        }
    });
    for (status, method, follows) in [
        (StatusCode::MULTIPLE_CHOICES, Method::POST, false),
        (StatusCode::NOT_MODIFIED, Method::GET, false),
        (StatusCode::MOVED_PERMANENTLY, Method::PUT, true),
        (StatusCode::FOUND, Method::PUT, true),
        (StatusCode::SEE_OTHER, Method::GET, true),
        (StatusCode::SEE_OTHER, Method::HEAD, true),
    ] {
        let origin_hits = Arc::new(AtomicUsize::new(0));
        let (origin_port, origin_task) = server(
            status,
            Some(format!("https://localhost:{target_port}/target")),
            acceptor.clone(),
            origin_hits.clone(),
        )
        .await;
        let policy = if status == StatusCode::NOT_MODIFIED {
            RedirectPolicy::Follow(RedirectRules::default())
        } else {
            RedirectPolicy::AllowHosts(vec![format!("localhost:{target_port}")])
        };
        let client = HttpxClient::new(ClientOptions {
            redirect: policy,
            tls_config: Some(client_config.clone()),
            timeout: Some(Duration::from_secs(5)),
            ..Default::default()
        });
        let payload = if method == Method::POST
            || method == Method::PUT
            || (method == Method::GET && follows)
        {
            Bytes::from_static(b"payload")
        } else {
            Bytes::new()
        };
        let mut request = Request::builder()
            .method(method.clone())
            .uri(format!("https://localhost:{origin_port}/source"));
        if method == Method::PUT || (method == Method::GET && follows) {
            request = request
                .header("content-type", "text/plain")
                .header("content-encoding", "identity");
        }
        let response = client
            .execute(request.body(payload).unwrap(), &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(
            response.status(),
            if follows { StatusCode::OK } else { status }
        );
        assert_eq!(origin_hits.load(Ordering::SeqCst), 1);
        if follows {
            let (actual_method, headers, body) =
                tokio::time::timeout(Duration::from_secs(5), rx.recv())
                    .await
                    .unwrap()
                    .unwrap();
            assert_eq!(
                actual_method,
                if method == Method::HEAD {
                    Method::HEAD
                } else {
                    Method::GET
                }
            );
            assert!(body.is_empty());
            for name in [
                "content-length",
                "content-type",
                "content-encoding",
                "transfer-encoding",
            ] {
                assert!(!headers.contains_key(name), "{name} forwarded");
            }
        } else {
            assert!(rx.try_recv().is_err(), "unexpected target request");
        }
        origin_task.abort();
        let _ = origin_task.await;
    }
    target_task.abort();
    let _ = target_task.await;
}
