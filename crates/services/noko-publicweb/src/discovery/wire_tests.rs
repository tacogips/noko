use super::*;
use noko_httpx::{ClientOptions, HttpxClient, RedirectPolicy};
use std::{future::Future, pin::Pin};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

struct Loopback {
    client: HttpxClient,
    uri: hyper::Uri,
}

impl HttpDoer for Loopback {
    fn execute<'a>(
        &'a self,
        mut request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<
        Box<dyn Future<Output = Result<Response<hyper::body::Incoming>, HttpxError>> + Send + 'a>,
    > {
        assert_eq!(
            request.uri(),
            "https://openrouter.ai/api/v1/chat/completions"
        );
        assert!(request.headers()[header::AUTHORIZATION].is_sensitive());
        *request.uri_mut() = self.uri.clone();
        self.client.execute(request, cancel)
    }
}

async fn fixture(
    status: &str,
    body: &'static str,
) -> (Loopback, tokio::task::JoinHandle<(String, bool)>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let status = status.to_owned();
    let task = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        let mut buffer = [0; 4096];
        loop {
            let n = stream.read(&mut buffer).await.unwrap();
            assert!(n > 0);
            request.extend_from_slice(&buffer[..n]);
            if let Some(end) = request.windows(4).position(|w| w == b"\r\n\r\n") {
                let headers = String::from_utf8_lossy(&request[..end]);
                let length: usize = headers
                    .lines()
                    .find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        name.eq_ignore_ascii_case("content-length")
                            .then(|| value.trim().parse().unwrap())
                    })
                    .unwrap();
                if request.len() >= end + 4 + length {
                    break;
                }
            }
        }
        let response = format!(
            "HTTP/1.1 {status}\r\nContent-Length: {}\r\nLocation: http://{address}/redirected\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(response.as_bytes()).await.unwrap();
        let followed = tokio::time::timeout(Duration::from_millis(200), listener.accept())
            .await
            .is_ok();
        (String::from_utf8(request).unwrap(), followed)
    });
    let client = HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        ..ClientOptions::default()
    });
    (
        Loopback {
            client,
            uri: format!("http://{address}/api/v1/chat/completions")
                .parse()
                .unwrap(),
        },
        task,
    )
}

fn query() -> DiscoveryQuery {
    DiscoveryQuery {
        query: "synthetic query".into(),
        max_results: 9,
        timeout: Duration::from_secs(2),
        cancellation: CancellationToken::new(),
    }
}

#[tokio::test]
async fn loopback_contract_and_redaction() {
    let (client, server) = fixture("200 OK", r#"{"choices":[{"message":{"annotations":[{"type":"url_citation","url_citation":{"url":"https://example.test/synthetic"}}]}}]}"#).await;
    let result = run(&client, Zeroizing::new("synthetic-token".into()), query())
        .await
        .unwrap();
    assert_eq!(result.urls, ["https://example.test/synthetic"]);
    let (request, followed) = server.await.unwrap();
    assert!(!followed);
    let (headers, body) = request.split_once("\r\n\r\n").unwrap();
    assert!(headers.starts_with("POST /api/v1/chat/completions HTTP/1.1\r\n"));
    assert!(
        headers
            .lines()
            .any(|l| l.eq_ignore_ascii_case("authorization: Bearer synthetic-token"))
    );
    assert!(
        headers
            .lines()
            .any(|l| l.eq_ignore_ascii_case("content-type: application/json"))
    );
    let json: Value = serde_json::from_str(body).unwrap();
    assert_eq!(json["model"], "openai/gpt-4.1-mini");
    assert_eq!(json["max_tokens"], 1000);
    assert_eq!(json["messages"][1]["content"], "synthetic query");
    assert_eq!(json["plugins"][0]["id"], "web");
    assert_eq!(json["plugins"][0]["engine"], "exa");
    assert_eq!(json["plugins"][0]["mode"], "auto");
    assert_eq!(json["plugins"][0]["max_results"], 5);
    assert_eq!(
        json["plugins"][0]["exclude_domains"],
        json!(["x.com", "*.x.com", "twitter.com", "*.twitter.com"])
    );
    let (client, server) = fixture("429 Too Many Requests", "synthetic-private-response").await;
    let error = run(&client, Zeroizing::new("synthetic-token".into()), query())
        .await
        .unwrap_err();
    assert_eq!(error, DiscoveryError::Status(429));
    let rendered = format!("{error:?} {error}");
    assert!(!rendered.contains("synthetic-token"));
    assert!(!rendered.contains("synthetic-private-response"));
    assert!(!server.await.unwrap().1);
}

#[tokio::test]
async fn loopback_redirect_is_not_followed() {
    let (client, server) = fixture("302 Found", "synthetic-redirect").await;
    assert_eq!(
        run(&client, Zeroizing::new("synthetic-token".into()), query()).await,
        Err(DiscoveryError::Redirect)
    );
    assert!(!server.await.unwrap().1);
}
