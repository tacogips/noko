use std::{
    fs,
    process::Command,
    time::{SystemTime, UNIX_EPOCH},
};

#[test]
fn environment_origin_rejects_untrusted_urls_before_connecting() {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let home = std::env::temp_dir().join(format!(
        "noko-webhooky-origin-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir(&home).unwrap();
    for origin in [
        "http://localhost:8080",
        "http://192.0.2.1:8080",
        "https://user@example.test",
        "https://example.test?x=1",
        "https://example.test#fragment",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-webhooky"))
            .args(["stream", "--fetch-uuid", "test", "--no-reconnect"])
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .env("WEBHOOKY_BASE_URL", origin)
            .env("WEBHOOKY_API_KEY", "synthetic-key")
            .env("WEBHOOKY_API_SECRET", "synthetic-secret")
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{origin}");
        assert_eq!(
            String::from_utf8_lossy(&output.stderr).trim(),
            "VALIDATION_ERROR: invalid Webhooky base URL",
            "{origin}"
        );
    }
    fs::remove_dir_all(home).unwrap();
}

#[test]
fn invalid_origin_does_not_dispatch() {
    let home =
        std::env::temp_dir().join(format!("noko-webhooky-no-dispatch-{}", std::process::id()));
    fs::create_dir_all(&home).expect("temporary home");
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("listener");
    listener
        .set_nonblocking(true)
        .expect("nonblocking listener");
    let origin = format!("http://{}?forbidden=1", listener.local_addr().unwrap());
    let output = Command::new(env!("CARGO_BIN_EXE_noko-webhooky"))
        .args(["stream", "--fetch-uuid", "test", "--no-reconnect"])
        .env("HOME", &home)
        .env("NOKO_STATE_DIR", &home)
        .env("WEBHOOKY_BASE_URL", origin)
        .env("WEBHOOKY_API_KEY", "synthetic-key")
        .env("WEBHOOKY_API_SECRET", "synthetic-secret")
        .output()
        .expect("execute Webhooky binary");
    assert_eq!(output.status.code(), Some(2));
    assert_eq!(
        String::from_utf8_lossy(&output.stderr).trim(),
        "VALIDATION_ERROR: invalid Webhooky base URL"
    );
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    fs::remove_dir_all(home).expect("remove temporary home");
}
