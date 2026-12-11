#![forbid(unsafe_code)]

use std::{fs, process::Command};

#[test]
fn configured_origin_rejects_untrusted_urls_before_dispatch() {
    let home = std::env::temp_dir().join(format!(
        "noko-calendar-writer-origin-{}",
        std::process::id()
    ));
    fs::create_dir_all(&home).expect("temporary home");
    for origin in [
        "http://localhost/calendar/v3/",
        "http://example.test/calendar/v3/",
        "http://user@127.0.0.1/calendar/v3/",
        "http://127.0.0.1/calendar/v3/?q=1",
        "http://127.0.0.1/calendar/v3/#fragment",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-calendar-writer"))
            .args(["calendars"])
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", &home)
            .env("NOKO_GOOGLE_CALENDAR_ACCESS_TOKEN", "synthetic-token")
            .env("NOKO_GOOGLE_CALENDAR_API_BASE_URL", origin)
            .output()
            .expect("execute calendar binary");
        assert_eq!(output.status.code(), Some(1), "{origin}: {output:?}");
        assert_eq!(
            String::from_utf8_lossy(&output.stderr).trim(),
            "VALIDATION_ERROR: invalid Calendar API base URL",
            "{origin}"
        );
    }
    fs::remove_dir_all(home).expect("remove temporary home");
}

#[test]
fn invalid_origin_does_not_dispatch() {
    let home = std::env::temp_dir().join(format!(
        "noko-calendar-writer-no-dispatch-{}",
        std::process::id()
    ));
    fs::create_dir_all(&home).expect("temporary home");
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("listener");
    listener
        .set_nonblocking(true)
        .expect("nonblocking listener");
    let origin = format!(
        "http://{}/calendar/v3/?forbidden=1",
        listener.local_addr().unwrap()
    );
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-calendar-writer"))
        .args(["calendars"])
        .env("HOME", &home)
        .env("NOKO_STATE_DIR", &home)
        .env("NOKO_GOOGLE_CALENDAR_ACCESS_TOKEN", "synthetic-token")
        .env("NOKO_GOOGLE_CALENDAR_API_BASE_URL", origin)
        .output()
        .expect("execute calendar binary");
    assert_eq!(output.status.code(), Some(1));
    assert_eq!(
        String::from_utf8_lossy(&output.stderr).trim(),
        "VALIDATION_ERROR: invalid Calendar API base URL"
    );
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    fs::remove_dir_all(home).expect("remove temporary home");
}
