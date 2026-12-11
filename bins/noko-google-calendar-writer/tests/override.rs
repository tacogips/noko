use std::{
    io::{Read, Write},
    net::TcpListener,
    process::Command,
    thread,
    time::{Duration, Instant},
};

#[test]
fn override_reaches_loopback_mock() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    let peer = thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(30);
        let mut stream = loop {
            match listener.accept() {
                Ok((stream, _)) => break stream,
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        && Instant::now() < deadline =>
                {
                    thread::sleep(Duration::from_millis(10))
                }
                Err(error) => panic!("mock accept failed: {error}"),
            }
        };
        stream.set_nonblocking(false).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(30)))
            .unwrap();
        let mut request = Vec::new();
        let mut chunk = [0; 4096];
        while !request.windows(4).any(|window| window == b"\r\n\r\n") {
            let count = stream.read(&mut chunk).unwrap();
            assert!(count > 0, "request ended before headers");
            request.extend_from_slice(&chunk[..count]);
            assert!(request.len() <= 16 * 1024, "request headers exceed limit");
        }
        let request = String::from_utf8_lossy(&request);
        assert!(
            request.starts_with("POST /calendar/v3/calendars/primary/events "),
            "{request}"
        );
        assert!(
            request
                .to_ascii_lowercase()
                .contains("authorization: bearer synthetic-token")
        );
        stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{}").unwrap();
    });
    let home = std::env::temp_dir().join(format!(
        "noko-calendar-writer-override-{}",
        std::process::id()
    ));
    std::fs::create_dir_all(&home).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-calendar-writer"))
        .env_clear()
        .env("HOME", &home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .args(["create", "primary", "{}"])
        .env("NOKO_GOOGLE_CALENDAR_ACCESS_TOKEN", "synthetic-token")
        .env(
            "NOKO_GOOGLE_CALENDAR_API_BASE_URL",
            format!("http://{address}/calendar/v3/"),
        )
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "child status: {:?}, stdout: {}, stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    peer.join().unwrap();
    std::fs::remove_dir_all(home).unwrap();
}
