use super::*;
use http::{Response, StatusCode};
use http_body_util::{BodyExt, Full};
use std::{convert::Infallible, io::Write};
use tokio::{net::TcpListener, sync::oneshot};
use tokio_rustls::TlsAcceptor;

#[tokio::test]
async fn upload_uses_tls_streams_headers_and_rejects_failure_without_retry() {
    for status in [
        StatusCode::OK,
        StatusCode::INTERNAL_SERVER_ERROR,
        StatusCode::TEMPORARY_REDIRECT,
    ] {
        let generated = rcgen::generate_simple_self_signed(vec!["rupload.facebook.com".into()])
            .expect("certificate");
        let cert = generated.cert.der().clone();
        let key = rustls_pki_types::PrivatePkcs8KeyDer::from(generated.key_pair.serialize_der());
        let config = rustls::ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(vec![cert.clone()], key.into())
            .expect("server config");
        let mut roots = rustls::RootCertStore::empty();
        roots.add(cert).expect("trusted certificate");
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("listen");
        let port = listener.local_addr().expect("address").port();
        let acceptor = TlsAcceptor::from(Arc::new(config));
        let (tx, rx) = oneshot::channel();
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.expect("connection");
            let stream = acceptor.accept(socket).await.expect("TLS");
            let tx = std::sync::Mutex::new(Some(tx));
            let service =
                hyper::service::service_fn(move |request: http::Request<hyper::body::Incoming>| {
                    let tx = tx.lock().expect("lock").take().expect("single request");
                    async move {
                        let (parts, body) = request.into_parts();
                        let data = body.collect().await.expect("body").to_bytes();
                        tx.send((parts, data)).expect("receiver");
                        Ok::<_, Infallible>(
                            Response::builder()
                                .status(status)
                                .header("location", "/redirect")
                                .body(Full::new(Bytes::from_static(br#"{"ok":true}"#)))
                                .expect("response"),
                        )
                    }
                });
            let _ = hyper::server::conn::http1::Builder::new()
                .serve_connection(TokioIo::new(stream), service)
                .await;
            assert!(
                tokio::time::timeout(Duration::from_millis(100), listener.accept())
                    .await
                    .is_err(),
                "unexpected retry"
            );
        });
        let mut file = tempfile::NamedTempFile::new().expect("file");
        let payload = vec![42u8; 140_000];
        file.write_all(&payload).expect("write");
        let result = upload_with_transport(
            "https://rupload.facebook.com/ig-api-upload/id",
            "test-token",
            file.path(),
            17,
            &CancellationToken::new(),
            ("127.0.0.1", port),
            roots,
        )
        .await;
        let (parts, body) = rx.await.expect("request captured");
        assert_eq!(parts.uri.path(), "/ig-api-upload/id");
        assert_eq!(parts.headers["authorization"], "OAuth test-token");
        assert_eq!(parts.headers["offset"], "17");
        assert_eq!(parts.headers["file_size"], "140000");
        assert_eq!(body.as_ref(), &payload[17..]);
        if status == StatusCode::OK {
            assert_eq!(result.expect("success")["ok"], true);
        } else {
            assert_eq!(result, Err("TRANSPORT_FAILED"));
        }
        server.await.expect("server task");
    }
}
