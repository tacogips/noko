use noko_google_auth::callback::{CallbackResult, validate_callback};
use noko_oauth::{CallbackRequest, QueryItem};

fn request(fields: &[(&str, &str)]) -> CallbackRequest {
    CallbackRequest {
        target: "/callback?query".into(),
        query: fields
            .iter()
            .map(|(key, value)| QueryItem {
                key: (*key).into(),
                value: Some((*value).into()),
            })
            .collect(),
    }
}
#[test]
fn callback_accepts_expected_code_and_rejects_untrusted_values() {
    assert_eq!(
        validate_callback(
            &request(&[("state", "expected"), ("code", "abc")]),
            "/callback",
            "expected"
        )
        .unwrap(),
        CallbackResult::Code("abc".into())
    );
    for fields in [
        vec![("state", "expected"), ("code", "é")],
        vec![
            ("state", "expected"),
            ("code", "abc"),
            ("state", "expected"),
        ],
        vec![
            ("state", "expected"),
            ("code", "abc"),
            ("iss", "https://evil.example"),
        ],
        vec![("state", "expected"), ("code", "abc"), ("error", "denied")],
    ] {
        assert!(validate_callback(&request(&fields), "/callback", "expected").is_err());
    }
}

#[tokio::test]
async fn invalid_probe_limit_responses_are_400() {
    use noko_google_auth::{callback::CallbackServer, error::CallbackError};
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio_util::sync::CancellationToken;
    let server = CallbackServer::bind("127.0.0.1".into(), 0, "/callback".into(), "expected".into())
        .await
        .unwrap();
    let addr = server.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        server
            .accept(
                &noko_clock::SystemClock,
                Duration::from_secs(5),
                CancellationToken::new(),
            )
            .await
    });
    for index in 0..32 {
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        let target = if index == 0 {
            "/callback?state=expected&code=%C2%80"
        } else {
            "/other?state=expected&code=x"
        };
        stream
            .write_all(format!("GET {target} HTTP/1.1\r\nHost: localhost\r\n\r\n").as_bytes())
            .await
            .unwrap();
        let mut response = Vec::new();
        stream.read_to_end(&mut response).await.unwrap();
        assert!(response.starts_with(b"HTTP/1.1 400"));
    }
    assert!(matches!(
        worker.await.unwrap(),
        Err(CallbackError::TooManyProbes)
    ));
}

#[tokio::test]
async fn invalid_non_ascii_probe_then_valid_callback_succeeds() {
    use noko_google_auth::callback::CallbackServer;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio_util::sync::CancellationToken;

    let server = CallbackServer::bind("127.0.0.1".into(), 0, "/callback".into(), "expected".into())
        .await
        .unwrap();
    let address = server.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        server
            .accept(
                &noko_clock::SystemClock,
                Duration::from_secs(5),
                CancellationToken::new(),
            )
            .await
    });
    for (target, status) in [
        (
            "/callback?state=expected&code=%C2%80",
            b"HTTP/1.1 400".as_slice(),
        ),
        (
            "/callback?state=expected&code=valid-code-123&iss=https%3A%2F%2Faccounts.google.com",
            b"HTTP/1.1 200".as_slice(),
        ),
    ] {
        let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
        stream
            .write_all(format!("GET {target} HTTP/1.1\r\nHost: localhost\r\n\r\n").as_bytes())
            .await
            .unwrap();
        let mut response = Vec::new();
        stream.read_to_end(&mut response).await.unwrap();
        assert!(
            response.starts_with(status),
            "{}",
            String::from_utf8_lossy(&response)
        );
    }
    assert_eq!(
        worker.await.unwrap().unwrap(),
        CallbackResult::Code("valid-code-123".into())
    );
}
