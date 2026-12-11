#![forbid(unsafe_code)]

use base64::{Engine as _, engine::general_purpose::STANDARD};
use std::{
    io::{Read, Write},
    net::TcpListener,
    process::Command,
    thread,
};

#[test]
fn redaction_failure_exits_two() {
    let home = std::env::temp_dir().join(format!("noko-webhooky-redaction-{}", std::process::id()));
    std::fs::create_dir_all(&home).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            let mut byte = [0];
            socket.read_exact(&mut byte).unwrap();
            request.push(byte[0]);
        }
        let request = String::from_utf8(request).unwrap();
        let key = request
            .lines()
            .find_map(|line| line.strip_prefix("Sec-WebSocket-Key: "))
            .unwrap();
        let accept = STANDARD.encode(
            ring::digest::digest(
                &ring::digest::SHA1_FOR_LEGACY_USE_ONLY,
                format!("{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11").as_bytes(),
            )
            .as_ref(),
        );
        write!(socket, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n").unwrap();
        let payload = br#"{"t":1,"fetched":false,"payload":{"value":"R"}}"#;
        socket.write_all(&[0x81, payload.len() as u8]).unwrap();
        socket.write_all(payload).unwrap();
    });
    let output = Command::new(env!("CARGO_BIN_EXE_noko-webhooky"))
        .env_clear()
        .env("HOME", &home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .env("WEBHOOKY_BASE_URL", format!("http://{address}"))
        .env("WEBHOOKY_API_KEY", "R")
        .env("WEBHOOKY_API_SECRET", "synthetic")
        .args(["stream", "--fetch-uuid", "fixture", "--no-reconnect"])
        .output()
        .unwrap();
    server.join().unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert_eq!(
        String::from_utf8_lossy(&output.stderr).trim(),
        "response could not be safely redacted"
    );
    std::fs::remove_dir_all(home).unwrap();
}

#[test]
fn diagnostic_collision_fails_closed() {
    let home =
        std::env::temp_dir().join(format!("noko-webhooky-diagnostic-{}", std::process::id()));
    std::fs::create_dir_all(&home).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko-webhooky"))
        .env_clear()
        .env("HOME", &home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .env("WEBHOOKY_API_KEY", "R")
        .args(["stream", "--fetch-uuid", "fixture"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert_eq!(
        String::from_utf8_lossy(&output.stderr).trim(),
        "REDACTION_FAILURE"
    );
    std::fs::remove_dir_all(home).unwrap();
}
