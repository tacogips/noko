use std::{
    io::{Read, Write},
    net::TcpListener,
    process::Command,
    thread,
};

const BIN: &str = env!("CARGO_BIN_EXE_noko-google-calendar-writer");
fn run(args: &[&str], base: Option<String>) -> std::process::Output {
    let mut command = Command::new(BIN);
    command
        .args(args)
        .env("NOKO_GOOGLE_CALENDAR_ACCESS_TOKEN", "synthetic-token");
    if let Some(base) = base {
        command.env("NOKO_GOOGLE_CALENDAR_API_BASE_URL", base);
    }
    command.output().unwrap()
}
fn call(args: &[&str], expected: &str) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let expected = expected.to_owned();
    let peer = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buf = [0; 8192];
        let n = stream.read(&mut buf).unwrap();
        let request = String::from_utf8_lossy(&buf[..n]);
        assert!(request.starts_with(&expected), "{request}");
        stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{}").unwrap();
    });
    let result = run(args, Some(format!("http://{address}/calendar/v3/")));
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    peer.join().unwrap();
}
#[test]
fn typed_and_raw_commands_reach_local_mock() {
    call(
        &[
            "free-busy",
            r#"{"timeMin":"2026-01-01T00:00:00Z","timeMax":"2026-01-02T00:00:00Z","items":[{"id":"primary"}]}"#,
        ],
        "POST /calendar/v3/freeBusy ",
    );
    call(
        &["raw-api", "GET", "/users/me/calendarList", "read"],
        "GET /calendar/v3/users/me/calendarList ",
    );
    call(
        &["graphql", "query", "{ calendars { id } }"],
        "GET /calendar/v3/users/me/calendarList ",
    );
}
#[test]
fn auth_commands_are_reachable_without_external_network() {
    let result = run(&["auth", "status"], None);
    assert!(result.status.success());
    for action in ["login", "refresh", "logout"] {
        let result = Command::new(BIN)
            .args(["auth", action])
            .env_clear()
            .output()
            .unwrap();
        assert!(!result.status.success());
        assert!(String::from_utf8_lossy(&result.stderr).contains("Authentication failed"));
    }
}
#[test]
fn writer_raw_post_reaches_local_mock() {
    call(
        &["raw-api", "POST", "/freeBusy", "write", "{}"],
        "POST /calendar/v3/freeBusy ",
    );
}
