#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn environment_base_urls_are_validated_before_command_dispatch() {
    let home = tempfile::tempdir().expect("temporary home");
    for variable in ["WRIKE_API_BASE_URL", "WRIKE_GATEWAY_API_BASE_URL"] {
        for (origin, accepted) in [
            ("https://example.test/api/v4", true),
            ("http://127.0.0.1:1234/api/v4", true),
            ("http://[::1]:1234/api/v4", true),
            ("http://localhost/api/v4", false),
            ("http://example.test/api/v4", false),
            ("http://user@127.0.0.1/api/v4", false),
            ("http://127.0.0.1/api/v4?q=1", false),
            ("http://127.0.0.1/api/v4#fragment", false),
        ] {
            let output = Command::new(env!("CARGO_BIN_EXE_noko-wrike-reader"))
                .arg("--help")
                .env("HOME", home.path())
                .env("NOKO_STATE_DIR", home.path())
                .env_remove("WRIKE_API_BASE_URL")
                .env_remove("WRIKE_GATEWAY_API_BASE_URL")
                .env_remove("WRIKE_ACCESS_TOKEN")
                .env_remove("WRIKE_GATEWAY_ACCESS_TOKEN")
                .env(variable, origin)
                .output()
                .expect("execute Wrike binary");
            assert_eq!(
                output.status.code(),
                Some(if accepted { 0 } else { 70 }),
                "{variable}: {origin}: {output:?}"
            );
            if !accepted {
                assert!(
                    String::from_utf8_lossy(&output.stderr)
                        .contains("VALIDATION_ERROR: invalid Wrike configuration")
                );
            }
        }
    }
}

#[test]
fn invalid_origin_does_not_dispatch() {
    let home = tempfile::tempdir().expect("temporary home");
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("listener");
    listener
        .set_nonblocking(true)
        .expect("nonblocking listener");
    let origin = format!(
        "http://{}/api/v4?forbidden=1",
        listener.local_addr().unwrap()
    );
    let output = Command::new(env!("CARGO_BIN_EXE_noko-wrike-reader"))
        .arg("--help")
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path())
        .env("WRIKE_API_BASE_URL", origin)
        .output()
        .expect("execute Wrike binary");
    assert_eq!(output.status.code(), Some(70));
    assert_eq!(
        String::from_utf8_lossy(&output.stderr).trim(),
        "VALIDATION_ERROR: invalid Wrike configuration"
    );
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
}
