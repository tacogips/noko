use crate::message::MESSAGE_RESPONSE_LIMIT;
use std::{
    io::{Read, Write},
    net::{Ipv4Addr, TcpListener},
    process::Command,
    thread,
    time::Duration,
};

pub(crate) fn test_client() -> crate::client::GmailHttpClient {
    let port: u16 = std::env::var("NOKO_TEST_GMAIL_PORT")
        .expect("fixture port is required")
        .parse()
        .expect("fixture port must be numeric");
    assert_ne!(port, 0);
    crate::client::GmailHttpClient::with_loopback(
        Duration::from_secs(5),
        &format!("http://127.0.0.1:{port}"),
    )
}

#[test]
#[ignore = "child fixture; invoked explicitly by reader_entrypoint_wire"]
fn reader_process_fixture() {
    let expected: u8 = std::env::var("NOKO_TEST_EXIT")
        .expect("fixture exit is required")
        .parse()
        .unwrap();
    assert_eq!(
        crate::reader_entrypoint::main(),
        std::process::ExitCode::from(expected)
    );
}

#[test]
fn reader_entrypoint_wire() {
    for (status, body, expected, diagnostic) in [
        (
            200,
            r#"{"id":"fixture-001","threadId":"thread","snippet":"invented","payload":"discard"}"#
                .to_owned(),
            0,
            "\"snippet\":\"invented\"",
        ),
        (401, "{}".to_owned(), 3, "Gmail authentication required"),
        (429, "{}".to_owned(), 6, "Gmail message request failed"),
        (
            200,
            "x".repeat(MESSAGE_RESPONSE_LIMIT as usize + 1),
            6,
            "Gmail message transport failed",
        ),
    ] {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        listener.set_nonblocking(true).unwrap();
        let server = thread::spawn(move || {
            let deadline = std::time::Instant::now() + Duration::from_secs(10);
            let (mut stream, _) = loop {
                match listener.accept() {
                    Ok(value) => break value,
                    Err(error)
                        if error.kind() == std::io::ErrorKind::WouldBlock
                            && std::time::Instant::now() < deadline =>
                    {
                        thread::sleep(Duration::from_millis(10))
                    }
                    Err(error) => panic!("fixture accept failed: {error}"),
                }
            };
            // Accepted sockets can inherit nonblocking mode on some platforms.
            stream.set_nonblocking(false).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut request = Vec::new();
            let mut byte = [0];
            while !request.ends_with(b"\r\n\r\n") && request.len() < 8192 {
                stream.read_exact(&mut byte).unwrap();
                request.push(byte[0]);
            }
            let _ = write!(
                stream,
                "HTTP/1.1 {status} Fixture\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            String::from_utf8(request).unwrap()
        });
        let mut child = Command::new(std::env::current_exe().unwrap());
        child
            .env_clear()
            .arg("--exact")
            .arg("reader_process::reader_process_fixture")
            .arg("--ignored")
            .arg("--nocapture")
            .env("NOKO_TEST_GMAIL_PORT", port.to_string())
            .env("NOKO_TEST_EXIT", expected.to_string())
            .env("NOKO_GMAIL_ACCESS_TOKEN", "fixture-gmail-token-not-valid");
        for (index, arg) in ["message", "get", "--id", "fixture-001"].iter().enumerate() {
            child.env(format!("NOKO_TEST_ARG_{}", index + 1), arg);
        }
        let output = child.output().unwrap();
        let request = server.join().unwrap();
        assert!(
            output.status.success(),
            "child failed: {} {}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        let output_text = format!(
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(
            output_text.contains("1 passed"),
            "fixture did not run: {output_text}"
        );
        assert!(output_text.contains(diagnostic), "{output_text}");
        assert!(!output_text.contains("discard"));
        assert!(request.starts_with("GET /gmail/v1/users/me/messages/fixture-001?format=metadata&fields=id,threadId,snippet HTTP/1.1\r\n"), "{request}");
        let auth: Vec<_> = request
            .lines()
            .filter(|line| line.to_ascii_lowercase().starts_with("authorization:"))
            .collect();
        assert_eq!(auth.len(), 1);
        assert_eq!(
            auth[0].to_ascii_lowercase(),
            "authorization: bearer fixture-gmail-token-not-valid"
        );
    }
}
