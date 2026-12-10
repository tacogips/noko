#![forbid(unsafe_code)]

use std::{
    io::{Read, Write},
    net::TcpListener,
    process::Command,
    thread,
};

#[test]
fn redaction_failure_exits_two_without_provider_output() {
    let home = std::env::temp_dir().join(format!("noko-calendar-redaction-{}", std::process::id()));
    std::fs::create_dir_all(&home).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = [0; 8192];
        let _ = stream.read(&mut request).unwrap();
        let body = r#"{"summary":"R"}"#;
        write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
    });
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-calendar-reader"))
        .env_clear()
        .env("HOME", &home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .env("NOKO_GOOGLE_CALENDAR_ACCESS_TOKEN", "R")
        .env(
            "NOKO_GOOGLE_CALENDAR_API_BASE_URL",
            format!("http://{address}/calendar/v3/"),
        )
        .arg("calendars")
        .output()
        .unwrap();
    server.join().unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    std::fs::remove_dir_all(home).unwrap();
}
