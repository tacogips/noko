#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_httpx::{IpGuard, PublicIpGuard};
use noko_plugin_webhooky_core::{Config, Record, StreamOptions, WebhookyError, reconnect_backoff};
use ring::{
    digest,
    rand::{SecureRandom, SystemRandom},
};
use std::{
    sync::{Arc, OnceLock},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::TcpStream,
};
use tokio_util::sync::CancellationToken;
use url::Url;

const MAX_FRAME: usize = 8 * 1024 * 1024;
const GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
type Socket = Box<dyn Io + Send + Unpin>;
trait Io: AsyncRead + AsyncWrite {}
impl<T: AsyncRead + AsyncWrite> Io for T {}
/// Returns the shared default TLS configuration, built once from the bundled web PKI roots.
fn default_tls_config() -> Arc<rustls::ClientConfig> {
    static DEFAULT: OnceLock<Arc<rustls::ClientConfig>> = OnceLock::new();
    Arc::clone(DEFAULT.get_or_init(|| {
        let roots =
            rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        Arc::new(
            rustls::ClientConfig::builder()
                .with_root_certificates(roots)
                .with_no_client_auth(),
        )
    }))
}
fn transport(_: impl std::fmt::Display) -> WebhookyError {
    WebhookyError::Transport("websocket transport failure".into())
}

/// Stream records until cancellation, normal close, or a terminal failure.
pub async fn stream<F, R>(
    config: &Config,
    fetch_uuid: &str,
    options: &StreamOptions,
    cancellation: CancellationToken,
    tls: Option<Arc<rustls::ClientConfig>>,
    mut on_record: F,
    mut on_ready: R,
) -> Result<(), WebhookyError>
where
    F: FnMut(Record),
    R: FnMut(),
{
    let mut attempt = 0u32;
    let mut count = 0usize;
    let mut keep_streaming = || {
        on_ready();
        false
    };
    loop {
        let result = tokio::select! {
            _ = cancellation.cancelled() => return Ok(()),
            result = session(config, fetch_uuid, options, tls.clone(), &mut on_record, &mut keep_streaming, &mut count) => result,
        };
        match result {
            Err(e) if e.is_terminal() || matches!(e, WebhookyError::InvalidConfig(_)) => {
                return Err(e);
            }
            Ok(()) if !options.reconnect || options.max_records.is_some_and(|n| count >= n) => {
                return Ok(());
            }
            Err(e) if !options.reconnect => return Err(e),
            _ => {}
        }
        attempt = attempt.saturating_add(1);
        let delay = reconnect_backoff(
            attempt,
            options.initial_backoff.as_millis().min(u64::MAX as u128) as u64,
            options.max_backoff.as_millis().min(u64::MAX as u128) as u64,
        );
        tokio::select! { _ = cancellation.cancelled() => return Ok(()), _ = tokio::time::sleep(Duration::from_millis(delay)) => {} }
    }
}

/// Open one header-authenticated session and stop when the relay sends its ready marker.
///
/// Discards any records, does not reconnect, and bounds the entire startup by the
/// configured timeout.
pub async fn wait_until_ready(config: &Config, fetch_uuid: &str) -> Result<(), WebhookyError> {
    let options = StreamOptions {
        reconnect: false,
        query_credentials: false,
        ..StreamOptions::default()
    };
    let mut ready = false;
    let mut discarded_records = 0;
    tokio::time::timeout(
        config.timeout,
        session(
            config,
            fetch_uuid,
            &options,
            None,
            &mut |_| {},
            &mut || {
                ready = true;
                true
            },
            &mut discarded_records,
        ),
    )
    .await
    .map_err(|_| WebhookyError::Transport("websocket readiness timed out".into()))??;
    if ready {
        Ok(())
    } else {
        Err(WebhookyError::Transport(
            "websocket closed before readiness".into(),
        ))
    }
}

async fn session<F, R>(
    config: &Config,
    fetch_uuid: &str,
    options: &StreamOptions,
    tls: Option<Arc<rustls::ClientConfig>>,
    on_record: &mut F,
    on_ready: &mut R,
    count: &mut usize,
) -> Result<(), WebhookyError>
where
    F: FnMut(Record),
    R: FnMut() -> bool,
{
    if fetch_uuid.is_empty()
        || !fetch_uuid
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
    {
        return Err(WebhookyError::InvalidConfig(
            "invalid fetch identifier".into(),
        ));
    }
    let mut url = noko_httpx::validate_endpoint(&config.base_url)
        .map_err(|_| WebhookyError::InvalidConfig("invalid base URL".into()))?;
    if !valid_base_url(&url) {
        return Err(WebhookyError::InvalidConfig("invalid base URL".into()));
    }
    let authorization = format!(
        "Bearer {}:{}",
        config.api_key.as_str(),
        config.api_secret.as_str()
    );
    if http::HeaderValue::from_str(&config.user_agent).is_err()
        || http::HeaderValue::from_str(&authorization).is_err()
    {
        return Err(WebhookyError::InvalidConfig(
            "invalid credential or user agent".into(),
        ));
    }
    let secure = matches!(url.scheme(), "https" | "wss");
    url.set_path(&format!("/_ws/{fetch_uuid}"));
    if options.query_credentials {
        url.query_pairs_mut()
            .append_pair("api_key", &config.api_key)
            .append_pair("api_secret", &config.api_secret);
    }
    let host = url
        .host_str()
        .ok_or_else(|| WebhookyError::InvalidConfig("missing host".into()))?
        .trim_start_matches('[')
        .trim_end_matches(']')
        .to_owned();
    let port = url
        .port_or_known_default()
        .unwrap_or(if secure { 443 } else { 80 });
    let addresses: Vec<_> = tokio::time::timeout(
        config.timeout,
        tokio::net::lookup_host((host.as_str(), port)),
    )
    .await
    .map_err(transport)?
    .map_err(transport)?
    .collect();
    let loopback_origin = host
        .parse::<std::net::IpAddr>()
        .is_ok_and(|ip| ip.is_loopback());
    if !loopback_origin {
        for address in &addresses {
            PublicIpGuard.validate_ip(address.ip()).map_err(transport)?;
        }
    }
    let tcp = tokio::time::timeout(config.timeout, TcpStream::connect(addresses.as_slice()))
        .await
        .map_err(transport)?
        .map_err(transport)?;
    let mut socket: Socket = if secure {
        let tls = tls.unwrap_or_else(default_tls_config);
        let name = rustls_pki_types::ServerName::try_from(host.clone()).map_err(transport)?;
        Box::new(
            tokio::time::timeout(
                config.timeout,
                tokio_rustls::TlsConnector::from(tls).connect(name, tcp),
            )
            .await
            .map_err(transport)?
            .map_err(transport)?,
        )
    } else {
        Box::new(tcp)
    };
    let mut nonce = [0u8; 16];
    SystemRandom::new().fill(&mut nonce).map_err(transport)?;
    let key = STANDARD.encode(nonce);
    let path = match url.query() {
        Some(q) => format!("{}?{q}", url.path()),
        None => url.path().to_owned(),
    };
    let authority = if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    };
    let mut request = format!(
        "GET {path} HTTP/1.1\r\nHost: {authority}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {key}\r\nUser-Agent: {}\r\n",
        config.user_agent
    );
    if !options.query_credentials {
        request.push_str(&format!("Authorization: {authorization}\r\n"));
    }
    for (name, value) in &config.extra_headers {
        if ["authorization", "host", "upgrade", "connection"]
            .iter()
            .any(|reserved| name.eq_ignore_ascii_case(reserved))
            || name.to_ascii_lowercase().starts_with("sec-websocket-")
        {
            continue;
        }
        if http::header::HeaderName::from_bytes(name.as_bytes()).is_err()
            || http::header::HeaderValue::from_str(value).is_err()
        {
            return Err(WebhookyError::InvalidConfig("invalid header".into()));
        }
        request.push_str(&format!("{name}: {value}\r\n"));
    }
    request.push_str("\r\n");
    let headers = tokio::time::timeout(config.timeout, async {
        socket
            .write_all(request.as_bytes())
            .await
            .map_err(transport)?;
        let mut headers = Vec::new();
        while !headers.ends_with(b"\r\n\r\n") {
            if headers.len() >= 16384 {
                return Err(transport("headers too large"));
            }
            headers.push(socket.read_u8().await.map_err(transport)?);
        }
        Ok::<_, WebhookyError>(headers)
    })
    .await
    .map_err(transport)??;
    let response = std::str::from_utf8(&headers).map_err(transport)?;
    let mut lines = response.split("\r\n");
    let status = lines.next().unwrap_or("");
    if status.starts_with("HTTP/1.1 401 ") || status.starts_with("HTTP/1.1 403 ") {
        return Err(WebhookyError::StreamClosedByServer);
    }
    if !status.starts_with("HTTP/1.1 101 ") {
        return Err(transport("upgrade refused"));
    }
    let expected = STANDARD.encode(
        digest::digest(
            &digest::SHA1_FOR_LEGACY_USE_ONLY,
            format!("{key}{GUID}").as_bytes(),
        )
        .as_ref(),
    );
    let mut accept = false;
    let mut upgrade = false;
    let mut connection = false;
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            let value = value.trim();
            if name.eq_ignore_ascii_case("sec-websocket-accept") {
                accept = value == expected;
            }
            if name.eq_ignore_ascii_case("upgrade") {
                upgrade = value.eq_ignore_ascii_case("websocket");
            }
            if name.eq_ignore_ascii_case("connection") {
                connection = value
                    .split(',')
                    .any(|v| v.trim().eq_ignore_ascii_case("upgrade"));
            }
        }
    }
    if !(accept && upgrade && connection) {
        return Err(transport("invalid upgrade"));
    }
    let mut fragments = Vec::new();
    let mut fragmented = false;
    loop {
        let (fin, opcode, payload) = read_frame(&mut socket).await?;
        match opcode {
            8 => {
                if payload.len() == 1 {
                    return Err(transport("invalid close"));
                }
                let code = if payload.len() >= 2 {
                    u16::from_be_bytes([payload[0], payload[1]])
                } else {
                    1000
                };
                if code == 1008 {
                    return Err(WebhookyError::StreamClosedByServer);
                }
                if code == 1000 || code == 1001 {
                    return Ok(());
                }
                return Err(transport("abnormal close"));
            }
            9 => write_frame(&mut socket, 10, &payload).await?,
            10 => {}
            1 | 2 if !fragmented => {
                fragments = payload;
                fragmented = !fin;
            }
            0 if fragmented => {
                if fragments.len().saturating_add(payload.len()) > MAX_FRAME {
                    return Err(WebhookyError::FrameTooLarge);
                }
                fragments.extend_from_slice(&payload);
                fragmented = !fin;
            }
            _ => return Err(transport("invalid frame sequence")),
        }
        if matches!(opcode, 0..=2) && !fragmented {
            if let Ok(value) = serde_json::from_slice::<serde_json::Value>(&fragments) {
                if value.get("type").and_then(|v| v.as_str()) == Some("ready") {
                    if on_ready() {
                        return Ok(());
                    }
                } else if let Ok(record) = serde_json::from_slice::<Record>(&fragments) {
                    on_record(scrub_record(config, &record)?);
                    *count += 1;
                    if options.max_records.is_some_and(|n| *count >= n) {
                        return Ok(());
                    }
                }
            }
            fragments.clear();
        }
    }
}

fn scrub_record(config: &Config, record: &Record) -> Result<Record, WebhookyError> {
    let input = serde_json::to_string(record).map_err(|_| noko_redact::RedactionFailure)?;
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(config.api_key.as_str());
    redactor.register_exact_secret(config.api_secret.as_str());
    let clean = redactor.scrub_json_response(&input)?;
    serde_json::from_str(&clean).map_err(|_| noko_redact::RedactionFailure.into())
}

fn valid_base_url(url: &Url) -> bool {
    noko_httpx::validate_endpoint(url.as_str()).is_ok()
}

async fn read_frame(socket: &mut Socket) -> Result<(bool, u8, Vec<u8>), WebhookyError> {
    let first = socket.read_u8().await.map_err(transport)?;
    let second = socket.read_u8().await.map_err(transport)?;
    let fin = first & 0x80 != 0;
    let opcode = first & 15;
    if first & 0x70 != 0 || second & 0x80 != 0 {
        return Err(transport("invalid frame"));
    }
    let len = match second & 127 {
        126 => socket.read_u16().await.map_err(transport)? as u64,
        127 => socket.read_u64().await.map_err(transport)?,
        n => n as u64,
    };
    if len > MAX_FRAME as u64 {
        return Err(WebhookyError::FrameTooLarge);
    }
    if opcode >= 8 && (!fin || len > 125) {
        return Err(transport("invalid control frame"));
    }
    let mut payload = vec![0; len as usize];
    socket.read_exact(&mut payload).await.map_err(transport)?;
    Ok((fin, opcode, payload))
}
async fn write_frame(socket: &mut Socket, opcode: u8, payload: &[u8]) -> Result<(), WebhookyError> {
    if payload.len() > 125 {
        return Err(transport("control frame too large"));
    }
    let mut mask = [0u8; 4];
    SystemRandom::new().fill(&mut mask).map_err(transport)?;
    let mut frame = vec![0x80 | opcode, 0x80 | payload.len() as u8];
    frame.extend_from_slice(&mask);
    frame.extend(payload.iter().enumerate().map(|(i, b)| b ^ mask[i % 4]));
    socket.write_all(&frame).await.map_err(transport)
}

#[cfg(test)]
mod base_url_tests {
    use super::*;

    #[test]
    fn credential_endpoint_requires_tls_or_loopback_ip() {
        for (value, allowed) in [
            ("https://service.example", true),
            ("wss://service.example", false),
            ("http://127.0.0.1:8080", true),
            ("ws://[::1]:8080", false),
            ("http://localhost:8080", false),
            ("ws://192.0.2.1:8080", false),
            ("https://user@service.example", false),
            ("https://service.example?key=value", false),
            ("https://service.example#fragment", false),
            ("http://2130706433:8080", true),
            ("http://0x7f.1:8080", true),
        ] {
            assert_eq!(
                valid_base_url(&Url::parse(value).unwrap()),
                allowed,
                "{value}"
            );
        }
    }
}

#[cfg(test)]
mod redaction_tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn repeated_overlapping_and_adjacent_credentials_do_not_reappear(secret in "[a-z]{4,12}") {
            let config = Config::new("https://example.invalid".into(), secret.clone(), format!("{secret}x"));
            let input = serde_json::json!({"t": 7, "fetched": false, "payload": {"value": format!("prefix {secret}x{secret}{secret} suffix")}});
            let record: Record = serde_json::from_value(input).unwrap();
            let text = serde_json::to_string(&scrub_record(&config, &record).unwrap()).unwrap();
            prop_assert!(!text.contains(&secret));
            prop_assert!(text.contains("[REDACTED]"));
        }
    }

    #[test]
    fn scalar_credentials_fail_closed() {
        for (secret, payload) in [("null", "null"), ("0", "0"), ("1", "1")] {
            let config = Config::new(
                "https://example.invalid".into(),
                secret.into(),
                "synthetic".into(),
            );
            let record: Record =
                serde_json::from_str(&format!(r#"{{"t":7,"fetched":false,"payload":{payload}}}"#))
                    .unwrap();
            assert!(matches!(
                scrub_record(&config, &record),
                Err(WebhookyError::Redaction(_))
            ));
        }
    }
}
