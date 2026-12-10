use std::{sync::Arc, time::Duration};

use noko_clock::FakeClock;
use noko_httpx::{ClientOptions, HttpxClient};
use noko_plugin_x_core::env::Secret;
use noko_plugin_x_read::stream::{StreamError, StreamExecutor, StreamKind, reconnect_backoff};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

async fn listener() -> TcpListener {
    TcpListener::bind("127.0.0.1:0").await.unwrap()
}

async fn read_request_headers(socket: &mut tokio::net::TcpStream) {
    let mut request = [0_u8; 16 * 1024];
    let mut used = 0;
    loop {
        assert!(used < request.len(), "request headers exceed limit");
        let n = socket.read(&mut request[used..]).await.unwrap();
        assert!(n > 0, "EOF before complete request headers");
        used += n;
        if request[..used].windows(4).any(|part| part == b"\r\n\r\n") {
            return;
        }
    }
}

fn executor(listener: &TcpListener) -> StreamExecutor {
    StreamExecutor::with_client(
        format!("http://{}", listener.local_addr().unwrap()),
        Arc::new(HttpxClient::new(ClientOptions::default())),
    )
}

#[tokio::test]
async fn streams_chunked_frames_immediately_and_stops_at_limit() {
    let listener = listener().await;
    let executor = executor(&listener);
    let (sent, received) = tokio::sync::oneshot::channel();
    let mut sent = Some(sent);
    let server = async {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = [0; 4096];
        let n = socket.read(&mut request).await.unwrap();
        let request = String::from_utf8_lossy(&request[..n]);
        assert!(request.starts_with("GET /2/tweets/sample/stream "));
        assert!(
            request
                .to_ascii_lowercase()
                .contains("authorization: bearer mock-token")
        );
        socket
            .write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
            .await
            .unwrap();
        for chunk in [b"\r\n{\"id\":".as_slice(), b"1}\r", b"\n"] {
            socket
                .write_all(format!("{:X}\r\n", chunk.len()).as_bytes())
                .await
                .unwrap();
            socket.write_all(chunk).await.unwrap();
            socket.write_all(b"\r\n").await.unwrap();
            tokio::task::yield_now().await;
        }
        tokio::time::timeout(Duration::from_secs(3), received)
            .await
            .unwrap()
            .unwrap();
        let chunk = b"\n{\"id\":2}\n{\"id\":3}\n";
        socket
            .write_all(format!("{:X}\r\n", chunk.len()).as_bytes())
            .await
            .unwrap();
        socket.write_all(chunk).await.unwrap();
        socket.write_all(b"\r\n").await.unwrap();
    };
    let token = Secret::new("mock-token".into());
    let mut events = Vec::new();
    let run = executor.run(
        StreamKind::Sample,
        2,
        Duration::from_secs(5),
        &token,
        |event| {
            events.push(event.to_vec());
            if let Some(sender) = sent.take() {
                let _ = sender.send(());
            }
            Ok(())
        },
    );
    let ((), result) = tokio::join!(server, run);
    assert_eq!(result, Ok(()));
    assert_eq!(events, [b"{\"id\":1}".to_vec(), b"{\"id\":2}".to_vec()]);
}

#[tokio::test]
async fn injected_clock_stops_stalled_response() {
    let listener = listener().await;
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let executor = executor(&listener)
        .with_clock(clock.clone())
        .with_header_timeout(Duration::from_secs(3600));
    let server = async {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = [0; 4096];
        let n = socket.read(&mut request).await.unwrap();
        assert!(String::from_utf8_lossy(&request[..n]).starts_with("GET /2/tweets/search/stream "));
        socket
            .write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
            .await
            .unwrap();
        while clock.pending_waiters() == 0 {
            tokio::task::yield_now().await;
        }
        clock.advance(Duration::from_secs(30));
    };
    let token = Secret::new("fixture".into());
    let run = executor.run(
        StreamKind::Filtered,
        100,
        Duration::from_secs(30),
        &token,
        |_| Ok(()),
    );
    let ((), result) = tokio::join!(server, run);
    assert_eq!(result, Ok(()));
}

#[tokio::test]
async fn connection_failure_is_redacted() {
    let listener = listener().await;
    let executor = executor(&listener);
    drop(listener);
    let token = Secret::new("sensitive-mock-token".into());
    let error = executor
        .run(
            StreamKind::Sample,
            1,
            Duration::from_secs(5),
            &token,
            |_| Ok(()),
        )
        .await
        .unwrap_err();
    assert_eq!(error, StreamError::Transport);
    assert!(!format!("{error:?} {error}").contains(token.expose()));
}

#[test]
fn backoff_is_bounded() {
    assert_eq!(reconnect_backoff(0), Duration::from_secs(1));
    assert_eq!(reconnect_backoff(4), Duration::from_secs(16));
    assert_eq!(reconnect_backoff(5), Duration::from_secs(30));
    assert_eq!(reconnect_backoff(u32::MAX), Duration::from_secs(30));
}

#[tokio::test]
async fn reconnects_after_completed_response() {
    let listener = listener().await;
    let executor = executor(&listener);
    let server = async {
        for id in 1..=2 {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0; 4096];
            assert!(socket.read(&mut request).await.unwrap() > 0);
            let body = format!("{{\"id\":{id}}}\n");
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            socket.write_all(response.as_bytes()).await.unwrap();
        }
    };
    let token = Secret::new("fixture".into());
    let mut events = Vec::new();
    let run = executor.run(
        StreamKind::Sample,
        2,
        Duration::from_secs(5),
        &token,
        |event| {
            events.push(event.to_vec());
            Ok(())
        },
    );
    let ((), result) = tokio::join!(server, run);
    assert_eq!(result, Ok(()));
    assert_eq!(events.len(), 2);
}

#[tokio::test]
async fn rejects_oversized_event() {
    let listener = listener().await;
    let executor = executor(&listener);
    let server = async {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = [0; 4096];
        assert!(socket.read(&mut request).await.unwrap() > 0);
        socket
            .write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
            .await
            .unwrap();
        let data = vec![b'x'; 1024 * 1024 + 3];
        socket
            .write_all(format!("{:X}\r\n", data.len()).as_bytes())
            .await
            .unwrap();
        let _ = socket.write_all(&data).await;
    };
    let token = Secret::new("fixture".into());
    let run = executor.run(
        StreamKind::Sample,
        1,
        Duration::from_secs(5),
        &token,
        |_| Ok(()),
    );
    let ((), result) = tokio::join!(server, run);
    assert_eq!(result, Err(StreamError::EventTooLarge));
}

/// Records reconnect waits (answered immediately) and never fires waits of an hour or more.
struct RecordingClock {
    waits: std::sync::Mutex<Vec<Duration>>,
}
impl noko_clock::Clock for RecordingClock {
    fn now(&self) -> noko_clock::InstantUtc {
        chrono::Utc::now()
    }
    fn sleep(
        &self,
        duration: Duration,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
        if duration >= Duration::from_secs(3600) {
            return Box::pin(std::future::pending());
        }
        self.waits.lock().unwrap().push(duration);
        Box::pin(std::future::ready(()))
    }
    fn sleep_until(
        &self,
        _: noko_clock::InstantUtc,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
        Box::pin(std::future::pending())
    }
}

#[tokio::test]
async fn silent_server_hits_header_timeout() {
    let listener = listener().await;
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let executor = executor(&listener).with_clock(clock.clone());
    let server = async {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = [0; 4096];
        let _ = socket.read(&mut request).await.unwrap();
        // Never answer: only the header timeout can end this attempt.
        while clock.pending_waiters() < 2 {
            tokio::task::yield_now().await;
        }
        clock.advance(Duration::from_secs(30));
        socket
    };
    let token = Secret::new("fixture".into());
    let run = executor.run(
        StreamKind::Sample,
        1,
        Duration::from_secs(3600),
        &token,
        |_| Ok(()),
    );
    let (_socket, result) =
        tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(server, run) })
            .await
            .expect("header timeout wall-clock guard");
    assert_eq!(result, Err(StreamError::Transport));
}

#[tokio::test]
async fn successful_responses_reset_the_reconnect_attempt_counter() {
    let listener = listener().await;
    let clock = Arc::new(RecordingClock {
        waits: Default::default(),
    });
    let executor = executor(&listener)
        .with_clock(clock.clone())
        .with_header_timeout(Duration::from_secs(7200));
    let server = async {
        for round in 0..5 {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0; 4096];
            let _ = socket.read(&mut request).await.unwrap();
            let body: &[u8] = if round == 4 { b"{\"id\":1}\n" } else { b"" };
            socket
                .write_all(
                    format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n", body.len()).as_bytes(),
                )
                .await
                .unwrap();
            socket.write_all(body).await.unwrap();
        }
    };
    let token = Secret::new("fixture".into());
    let run = executor.run(
        StreamKind::Sample,
        1,
        Duration::from_secs(3600),
        &token,
        |_| Ok(()),
    );
    let ((), result) = tokio::join!(server, run);
    assert_eq!(result, Ok(()));
    // Without a reset the waits would grow 1, 2, 4, 8 seconds.
    assert_eq!(
        *clock.waits.lock().unwrap(),
        vec![Duration::from_secs(1); 4]
    );
}

#[tokio::test]
async fn persistent_reconnect_failures_end_with_transport_error() {
    let listener = listener().await;
    let clock = Arc::new(RecordingClock {
        waits: Default::default(),
    });
    let executor = executor(&listener)
        .with_clock(clock)
        .with_header_timeout(Duration::from_secs(7200));
    let server = async {
        for round in 0..6 {
            let (mut socket, _) = listener.accept().await.unwrap();
            read_request_headers(&mut socket).await;
            if round == 0 {
                socket
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n{\"id\":1}\n")
                    .await
                    .unwrap();
            }
        }
    };
    let token = Secret::new("fixture".into());
    let run = executor.run(
        StreamKind::Sample,
        2,
        Duration::from_secs(3600),
        &token,
        |_| Ok(()),
    );
    let (_, result) =
        tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(server, run) })
            .await
            .expect("failure cap must terminate");
    assert_eq!(result, Err(StreamError::Transport));
}

#[tokio::test]
async fn successful_reconnect_resets_failure_streak() {
    let listener = listener().await;
    let clock = Arc::new(RecordingClock {
        waits: Default::default(),
    });
    let executor = executor(&listener)
        .with_clock(clock.clone())
        .with_header_timeout(Duration::from_secs(7200));
    let server = async {
        for round in 0..11 {
            let (mut socket, _) = listener.accept().await.unwrap();
            read_request_headers(&mut socket).await;
            if round == 0 || round == 5 || round == 10 {
                socket
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n{\"id\":1}\n")
                    .await
                    .unwrap();
            }
        }
    };
    let token = Secret::new("fixture".into());
    let run = executor.run(
        StreamKind::Sample,
        3,
        Duration::from_secs(3600),
        &token,
        |_| Ok(()),
    );
    let (_, result) =
        tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(server, run) })
            .await
            .expect("reconnect guard");
    assert_eq!(result, Ok(()));
    let waits = clock.waits.lock().unwrap();
    assert_eq!(&waits[..5], &waits[5..10]);
}
