#![cfg(feature = "loopback-test")]

use std::{
    io::Write,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    process::Command,
};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

#[tokio::test(flavor = "multi_thread")]
async fn provider_scalar_collision_fails_closed() {
    let home = tempfile::tempdir().unwrap();
    let state = home.path().join("state");
    let profile = state.join("noko-google-docs/providers/reader/docs-reader");
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&profile)
        .unwrap();
    let mut token = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(profile.join("token.json"))
        .unwrap();
    token
        .write_all(
            br#"{"access_token":"1","refresh_token":"fixture-refresh","expires_at":4102444800}"#,
        )
        .unwrap();
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/v1/documents/fixture"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(r#"{"value":1}"#, "application/json"))
        .expect(1)
        .mount(&server)
        .await;
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
        .env_clear().env("HOME", home.path()).env("NOKO_STATE_DIR", &state).env("XDG_STATE_HOME", &state)
        .env("NOKO_GDOCS_TEST_LOOPBACK", server.uri())
        .env("NOKO_GOOGLE_DOCS_OAUTH_CLIENT_JSON", r#"{"installed":{"client_id":"fixture","auth_uri":"https://accounts.google.com/o/oauth2/v2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:12345/callback"]}}"#)
        .args(["document", "get", "--document-id", "fixture"]).output().unwrap();
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(output.stdout.is_empty(), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("REDACTION_FAILURE"),
        "{output:?}"
    );
}

#[test]
fn unsafe_loopback_origin_is_rejected_before_dispatch() {
    let home = tempfile::tempdir().unwrap();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let port = listener.local_addr().unwrap().port();
    for origin in [
        format!("http://example.invalid:{port}"),
        format!("http://user@127.0.0.1:{port}"),
        format!("http://127.0.0.1:{port}?q=1"),
        format!("http://127.0.0.1:{port}#fragment"),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("NOKO_GDOCS_TEST_LOOPBACK", &origin)
            .args(["document", "get", "--document-id", "fixture"])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{origin}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stdout)
                .contains("VALIDATION_ERROR: invalid Google Documents loopback URL"),
            "{origin}: {output:?}"
        );
        assert_eq!(
            listener.accept().unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
    }
}
