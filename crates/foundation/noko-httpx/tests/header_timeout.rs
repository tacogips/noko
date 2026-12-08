use bytes::Bytes;
use http::Request;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, HttpxError, Outcome};
use std::{io, time::Duration};
use tokio::net::TcpListener;
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn header_timeout_is_reported_as_timed_out() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    // Accept the connection and keep it open without ever answering.
    let server = tokio::spawn(async move {
        let _socket = listener.accept().await.unwrap();
        std::future::pending::<()>().await;
    });
    let client = HttpxClient::new(ClientOptions {
        header_timeout: Some(Duration::from_millis(100)),
        timeout: Some(Duration::from_secs(10)),
        ..Default::default()
    });
    let request = Request::get(format!("http://127.0.0.1:{port}/"))
        .body(Bytes::new())
        .unwrap();
    let result = client.execute(request, &CancellationToken::new()).await;
    server.abort();
    let _ = server.await;
    let Err(HttpxError::Transport { failure, source }) = result else {
        panic!("expected a transport failure, got {result:?}");
    };
    let error = source.downcast_ref::<io::Error>().expect("io source");
    assert_eq!(error.kind(), io::ErrorKind::TimedOut);
    // The request was handed to the connection, so its outcome stays unknown.
    assert_eq!(failure.outcome(), Outcome::Unknown);
}
