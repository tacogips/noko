use super::*;
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

fn config(path: &str, maximum: usize, response_limit: usize) -> CollectConfig {
    let options = json!({"kind":"index", "url":format!("https://fixture.invalid{path}"),
        "start":"2020-01-01T00:00:00Z", "end":"2021-01-01T00:00:00Z",
        "maximumItems":20, "max_response_bytes":response_limit,
        "index":{"linkPattern":"^/article/[a-z]+$", "maximumArticles":maximum}});
    CollectConfig::parse(json!({"options":options}).to_string().as_bytes(), None).unwrap()
}

#[tokio::test]
async fn index_collection_uses_bounded_same_origin_requests() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let requests = Arc::new(Mutex::new(Vec::new()));
    let recorded = Arc::clone(&requests);
    let (stop, mut stopped) = tokio::sync::oneshot::channel::<()>();
    let server = tokio::spawn(async move {
        loop {
            let accepted = tokio::select! {
                result = listener.accept() => result.unwrap(),
                _ = &mut stopped => break,
            };
            let (mut stream, _) = accepted;
            let mut data = vec![0; 8192];
            let n = stream.read(&mut data).await.unwrap();
            let request = String::from_utf8_lossy(&data[..n]);
            let line = request.lines().next().unwrap().to_owned();
            recorded.lock().unwrap().push(line.clone());
            let (status, location, body) = match line.as_str() {
                "GET /start HTTP/1.1" => ("302 Found", Some("/listing"), String::new()),
                "GET /listing HTTP/1.1" => ("200 OK", None, r#"<a href='/article/one?x=1#f'>one</a><a href='/article/one'>duplicate</a><a href='https://other.invalid/article/no'>other</a><a href='/article/two'>two</a><a href='/article/three'>three</a>"#.to_owned()),
                "GET /article/one HTTP/1.1" => ("200 OK", None, "<title>Synthetic one</title><meta property='article:published_time' content='2020-06-01T00:00:00Z'>".to_owned()),
                "GET /article/two HTTP/1.1" => ("302 Found", Some("/article/three"), String::new()),
                "GET /escape HTTP/1.1" => ("302 Found", Some("https://other.invalid/remote"), String::new()),
                "GET /large HTTP/1.1" => ("200 OK", None, "x".repeat(4096)),
                "GET /loop HTTP/1.1" => ("302 Found", Some("/loop"), String::new()),
                _ => panic!("unexpected fixture request"),
            };
            let location = location
                .map(|v| format!("Location: {v}\r\n"))
                .unwrap_or_default();
            let response = format!(
                "HTTP/1.1 {status}\r\n{location}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes()).await;
        }
    });
    LOOPBACK_INDEX.scope(address, async {
        let output = inspect_index(&config("/start", 2, 2048)).await.unwrap();
        assert_eq!(output["scan"], json!({"coverage":"current-index-only", "listing_discovered":3, "attempted":2, "unavailable":1}));
        assert_eq!(output["records"].as_array().unwrap().len(), 1);
        assert_eq!(output["records"][0]["title"], "Synthetic one");
        assert_eq!(output["records"][0]["url"], "https://fixture.invalid/article/one");
        assert_eq!(output["records"][0]["published_at"], "2020-06-01T00:00:00+00:00");
        assert_eq!(output["status"], "partial_failed");
        assert!(inspect_index(&config("/escape", 2, 2048)).await.is_err());
        assert!(inspect_index(&config("/large", 2, 128)).await.is_err());
        assert!(inspect_index(&config("/loop", 2, 2048)).await.is_err());
        assert!(inspect_index(&config("/start", 2, 2048)).await.is_ok());
    }).await;
    stop.send(()).unwrap();
    server.await.unwrap();
    assert_eq!(
        *requests.lock().unwrap(),
        vec![
            "GET /start HTTP/1.1",
            "GET /listing HTTP/1.1",
            "GET /article/one HTTP/1.1",
            "GET /article/two HTTP/1.1",
            "GET /escape HTTP/1.1",
            "GET /large HTTP/1.1",
            "GET /loop HTTP/1.1",
            "GET /loop HTTP/1.1",
            "GET /loop HTTP/1.1",
            "GET /loop HTTP/1.1",
            "GET /start HTTP/1.1",
            "GET /listing HTTP/1.1",
            "GET /article/one HTTP/1.1",
            "GET /article/two HTTP/1.1",
        ]
    );
}
