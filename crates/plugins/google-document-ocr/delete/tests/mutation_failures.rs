use bytes::Bytes;
use noko_plugin_gocr_core::OcrTransport;
use tokio::io::AsyncReadExt;
use tokio::net::TcpListener;
use tokio::time::{Duration, timeout};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

fn request(url: &str) -> http::Request<Bytes> {
    http::Request::builder()
        .method("DELETE")
        .uri(url)
        .body(Bytes::from_static(b"{}"))
        .expect("request")
}

#[tokio::test]
async fn deleter_5xx_is_unknown_and_not_retried() {
    let server = MockServer::start().await;
    Mock::given(method("DELETE"))
        .and(path("/process"))
        .respond_with(ResponseTemplate::new(503))
        .expect(1)
        .mount(&server)
        .await;
    let error = noko_plugin_gocr_delete::execute(
        &OcrTransport::default(),
        "x.delete",
        request(&format!("{}/process", server.uri())),
        &CancellationToken::new(),
    )
    .await
    .expect_err("503 is a failure");
    assert_eq!(error["error"]["outcomeUnknown"], true);
    server.verify().await;
}

#[tokio::test]
async fn deleter_connection_reset_is_unknown_and_not_retried() {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let address = listener.local_addr().expect("address");
    let server = tokio::spawn(async move {
        let (mut stream, _) = timeout(Duration::from_secs(2), listener.accept())
            .await
            .expect("first accept timeout")
            .expect("first accept");
        let mut buffer = [0; 1024];
        timeout(Duration::from_secs(2), stream.read(&mut buffer))
            .await
            .expect("request timeout")
            .expect("read request");
        drop(stream);
        timeout(Duration::from_millis(300), listener.accept())
            .await
            .is_err()
    });
    let error = noko_plugin_gocr_delete::execute(
        &OcrTransport::default(),
        "x.delete",
        request(&format!("http://{address}/process")),
        &CancellationToken::new(),
    )
    .await
    .expect_err("reset is a failure");
    assert_eq!(error["error"]["outcomeUnknown"], true);
    assert!(
        server.await.expect("server task"),
        "unexpected retry connection"
    );
}
