use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_plugin_webhooky_core::{Config, StreamOptions, WebhookyError};
use ring::digest;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};
use tokio_util::sync::CancellationToken;

async fn mock(frames: Vec<u8>) -> (String, tokio::task::JoinHandle<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let task = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        let request = String::from_utf8(request).unwrap();
        let key = request
            .lines()
            .find_map(|l| l.strip_prefix("Sec-WebSocket-Key: "))
            .unwrap();
        let accept = STANDARD.encode(
            digest::digest(
                &digest::SHA1_FOR_LEGACY_USE_ONLY,
                format!("{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11").as_bytes(),
            )
            .as_ref(),
        );
        socket.write_all(format!("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n").as_bytes()).await.unwrap();
        socket.write_all(&frames).await.unwrap();
        request
    });
    (format!("http://{address}"), task)
}
async fn run(frames: Vec<u8>, reconnect: bool) -> (Result<(), WebhookyError>, Vec<String>, String) {
    let (base, server) = mock(frames).await;
    let mut config = Config::new(base, "key".into(), "secret".into());
    config
        .extra_headers
        .insert("authorization".into(), "evil".into());
    config.extra_headers.insert("Host".into(), "evil".into());
    let options = StreamOptions {
        reconnect,
        ..Default::default()
    };
    let mut records = Vec::new();
    let result = noko_plugin_webhooky_stream::stream(
        &config,
        "abc",
        &options,
        CancellationToken::new(),
        None,
        |r| records.push(r.payload.get().to_owned()),
        || {},
    )
    .await;
    (result, records, server.await.unwrap())
}
#[tokio::test]
async fn policy_close_is_terminal_even_with_reconnect() {
    let (result, _, request) = run(vec![0x88, 2, 3, 240], true).await;
    assert!(matches!(result, Err(WebhookyError::StreamClosedByServer)));
    assert!(request.contains("Authorization: Bearer key:secret\r\n"));
    assert!(!request.contains("evil"));
}
#[tokio::test]
async fn normal_close_and_raw_payload() {
    let payload = br#"{"t":1,"fetched":false,"payload":{"number":9007199254740993}}"#;
    let mut frames = vec![0x81, payload.len() as u8];
    frames.extend_from_slice(payload);
    frames.extend_from_slice(&[0x88, 2, 3, 232]);
    let (result, records, _) = run(frames, false).await;
    assert!(result.is_ok());
    assert_eq!(records, [r#"{"number":9007199254740993}"#]);
}
#[tokio::test]
async fn oversize_frame_is_rejected_before_allocation() {
    let mut frame = vec![0x82, 127];
    frame.extend_from_slice(&(8_388_609u64).to_be_bytes());
    let (result, _, _) = run(frame, false).await;
    assert!(matches!(result, Err(WebhookyError::FrameTooLarge)));
}
#[tokio::test]
async fn newline_in_credentials_rejected_before_connect() {
    let cfg = Config::new(
        "http://127.0.0.1:1".into(),
        "key\r\nX-Injected: yes".into(),
        "secret".into(),
    );
    let result = noko_plugin_webhooky_stream::stream(
        &cfg,
        "id",
        &StreamOptions {
            reconnect: false,
            ..Default::default()
        },
        CancellationToken::new(),
        None,
        |_| {},
        || {},
    )
    .await;
    assert!(matches!(result, Err(WebhookyError::InvalidConfig(_))));
}

#[tokio::test]
async fn tls_loopback_and_close_1001() {
    use std::sync::Arc;
    let generated = rcgen::generate_simple_self_signed(vec!["127.0.0.1".into()]).unwrap();
    let cert = generated.cert.der().clone();
    let key = rustls_pki_types::PrivatePkcs8KeyDer::from(generated.key_pair.serialize_der());
    let server = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(vec![cert.clone()], key.into())
        .unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert).unwrap();
    let client = Arc::new(
        rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth(),
    );
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let task = tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.unwrap();
        let mut socket = tokio_rustls::TlsAcceptor::from(Arc::new(server))
            .accept(tcp)
            .await
            .unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        let request = String::from_utf8(request).unwrap();
        let key = request
            .lines()
            .find_map(|l| l.strip_prefix("Sec-WebSocket-Key: "))
            .unwrap();
        let accept = STANDARD.encode(
            digest::digest(
                &digest::SHA1_FOR_LEGACY_USE_ONLY,
                format!("{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11").as_bytes(),
            )
            .as_ref(),
        );
        socket.write_all(format!("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n").as_bytes()).await.unwrap();
        socket.write_all(&[0x88, 2, 3, 233]).await.unwrap();
    });
    let cfg = Config::new(
        format!("https://127.0.0.1:{port}"),
        "key".into(),
        "secret".into(),
    );
    let result = noko_plugin_webhooky_stream::stream(
        &cfg,
        "id",
        &StreamOptions {
            reconnect: false,
            ..Default::default()
        },
        CancellationToken::new(),
        Some(client),
        |_| {},
        || {},
    )
    .await;
    assert!(result.is_ok());
    task.await.unwrap();
}

#[tokio::test]
async fn fragmented_record_is_reassembled() {
    let first = br#"{"t":1,"fetched":false,"#;
    let last = br#""payload":{"x":1}}"#;
    let mut frames = vec![0x01, first.len() as u8];
    frames.extend_from_slice(first);
    frames.extend_from_slice(&[0x80, last.len() as u8]);
    frames.extend_from_slice(last);
    frames.extend_from_slice(&[0x88, 2, 3, 232]);
    let (result, records, _) = run(frames, false).await;
    assert!(result.is_ok());
    assert_eq!(records, [r#"{"x":1}"#]);
}

#[tokio::test]
async fn cancellation_is_clean() {
    let token = CancellationToken::new();
    token.cancel();
    let cfg = Config::new("http://127.0.0.1:1".into(), "k".into(), "s".into());
    let result = noko_plugin_webhooky_stream::stream(
        &cfg,
        "id",
        &StreamOptions::default(),
        token,
        None,
        |_| {},
        || {},
    )
    .await;
    assert!(result.is_ok());
}

#[tokio::test]
async fn invalid_configuration_does_not_reconnect() {
    let cfg = Config::new("not a URL".into(), "k".into(), "s".into());
    let result = tokio::time::timeout(
        std::time::Duration::from_millis(100),
        noko_plugin_webhooky_stream::stream(
            &cfg,
            "id",
            &StreamOptions::default(),
            CancellationToken::new(),
            None,
            |_| {},
            || {},
        ),
    )
    .await
    .expect("invalid configuration must return promptly");
    assert!(matches!(result, Err(WebhookyError::InvalidConfig(_))));
}

#[tokio::test]
async fn readiness_stops_at_first_marker_with_header_only_auth() {
    let before = br#"{"t":1,"fetched":false,"payload":{"fixture":"discard"}}"#;
    let ready = br#"{"type":"ready"}"#;
    let mut frames = vec![0x81, before.len() as u8];
    frames.extend_from_slice(before);
    frames.extend_from_slice(&[0x81, ready.len() as u8]);
    frames.extend_from_slice(ready);
    // Reading after readiness would fail on this oversized frame header.
    frames.extend_from_slice(&[0x82, 127]);
    frames.extend_from_slice(&(8_388_609u64).to_be_bytes());

    let (base, server) = mock(frames).await;
    let mut config = Config::new(base, "fixture-key".into(), "fixture-secret".into());
    config.timeout = std::time::Duration::from_secs(1);
    noko_plugin_webhooky_stream::wait_until_ready(&config, "fixture-source")
        .await
        .expect("receive readiness before later frames");

    let request = server.await.unwrap();
    assert_eq!(
        request.lines().next(),
        Some("GET /_ws/fixture-source HTTP/1.1")
    );
    assert_eq!(
        request
            .lines()
            .filter(|line| line.starts_with("Authorization: "))
            .collect::<Vec<_>>(),
        ["Authorization: Bearer fixture-key:fixture-secret"]
    );
}

#[tokio::test]
async fn readiness_fails_on_normal_close_before_marker() {
    let (base, server) = mock(vec![0x88, 2, 3, 232]).await;
    let mut config = Config::new(base, "fixture-key".into(), "fixture-secret".into());
    config.timeout = std::time::Duration::from_secs(1);
    let result = noko_plugin_webhooky_stream::wait_until_ready(&config, "fixture-source").await;
    assert!(matches!(
        result,
        Err(WebhookyError::Transport(message)) if message == "websocket closed before readiness"
    ));
    server.await.unwrap();
}

#[tokio::test]
async fn readiness_times_out_during_a_stalled_upgrade() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        socket.read_to_end(&mut request).await.unwrap();
        request
    });
    let mut config = Config::new(base, "fixture-key".into(), "fixture-secret".into());
    config.timeout = std::time::Duration::from_secs(1);
    let result = noko_plugin_webhooky_stream::wait_until_ready(&config, "fixture-source").await;
    assert!(matches!(result, Err(WebhookyError::Transport(_))));
    let request = server.await.unwrap();
    assert!(request.starts_with(b"GET /_ws/fixture-source HTTP/1.1\r\n"));
}

#[tokio::test]
async fn records_scrub_both_credentials_before_callback() {
    let payload = br#"{"t":7,"fetched":false,"payload":{"value":"keysecretkey"}}"#;
    let mut frames = vec![0x81, payload.len() as u8];
    frames.extend_from_slice(payload);
    frames.extend_from_slice(&[0x88, 2, 3, 232]);
    let (result, records, _) = run(frames, false).await;
    assert!(result.is_ok());
    assert_eq!(records.len(), 1);
    assert!(!records[0].contains("key"));
    assert!(!records[0].contains("secret"));
    assert!(records[0].contains("[REDACTED]"));
}

#[tokio::test]
async fn impossible_redaction_is_terminal_without_callback_even_when_reconnecting() {
    let payload = br#"{"t":1,"fetched":false,"payload":{"value":"secret"}}"#;
    let mut frames = vec![0x81, payload.len() as u8];
    frames.extend_from_slice(payload);
    let (base, server) = mock(frames).await;
    let config = Config::new(base, "1".into(), "secret".into());
    let mut count = 0;
    let result = noko_plugin_webhooky_stream::stream(
        &config,
        "abc",
        &StreamOptions::default(),
        CancellationToken::new(),
        None,
        |_| count += 1,
        || {},
    )
    .await;
    assert!(matches!(result, Err(WebhookyError::Redaction(_))));
    assert_eq!(count, 0);
    server.await.unwrap();
}

#[tokio::test]
async fn stalled_upgrade_is_bounded_for_stream() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut config = Config::new(
        format!("http://{}", listener.local_addr().unwrap()),
        "key".into(),
        "secret".into(),
    );
    config.timeout = std::time::Duration::from_millis(100);
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut buf = Vec::new();
        socket.read_to_end(&mut buf).await.unwrap();
    });
    let result = noko_plugin_webhooky_stream::stream(
        &config,
        "id",
        &StreamOptions {
            reconnect: false,
            ..Default::default()
        },
        CancellationToken::new(),
        None,
        |_| {},
        || {},
    )
    .await;
    assert!(matches!(result, Err(WebhookyError::Transport(_))));
    server.await.unwrap();
}

#[tokio::test]
async fn non_literal_loopback_is_rejected_before_dial() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let config = Config::new(
        format!(
            "https://localhost:{}",
            listener.local_addr().unwrap().port()
        ),
        "key".into(),
        "secret".into(),
    );
    let result = noko_plugin_webhooky_stream::stream(
        &config,
        "id",
        &StreamOptions {
            reconnect: false,
            ..Default::default()
        },
        CancellationToken::new(),
        None,
        |_| {},
        || {},
    )
    .await;
    assert!(matches!(result, Err(WebhookyError::Transport(_))));
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(100), listener.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn ipv6_literal_uses_single_host_brackets() {
    let Ok(listener) = TcpListener::bind("[::1]:0").await else {
        return;
    };
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(socket.read_u8().await.unwrap());
        }
        String::from_utf8(request).unwrap()
    });
    let config = Config::new(
        format!("http://[::1]:{port}"),
        "key".into(),
        "secret".into(),
    );
    let _ = noko_plugin_webhooky_stream::stream(
        &config,
        "id",
        &StreamOptions {
            reconnect: false,
            ..Default::default()
        },
        CancellationToken::new(),
        None,
        |_| {},
        || {},
    )
    .await;
    assert!(
        server
            .await
            .unwrap()
            .contains(&format!("Host: [::1]:{port}\r\n"))
    );
}
