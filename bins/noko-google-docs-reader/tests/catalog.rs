use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog};
use std::process::Command;

#[test]
fn drive_pagination_command_is_not_exposed_by_docs_reader() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["files", "list", "--dry-run"])
        .output()
        .expect("run reader");
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stdout).contains("FORBIDDEN_COMMAND"));
}

#[cfg(feature = "loopback-test")]
#[tokio::test(flavor = "multi_thread")]
async fn subprocess_refreshes_expired_stored_token_before_document_request() {
    use std::io::Write;
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{header, method, path},
    };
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
            br#"{"access_token":"expired","refresh_token":"fixture-refresh","expires_at":1}"#,
        )
        .unwrap();
    let server = MockServer::start().await;
    Mock::given(method("POST")).and(path("/token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(noko_plugin_gdocs_cli::serde_json::json!({"access_token":"refreshed-fixture","expires_in":3600}))).expect(1).mount(&server).await;
    Mock::given(method("GET"))
        .and(path("/v1/documents/fixture"))
        .and(header("authorization", "Bearer refreshed-fixture"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(noko_plugin_gdocs_cli::serde_json::json!({"documentId":"fixture"})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
        .env_clear().env("HOME", home.path()).env("NOKO_STATE_DIR", &state).env("XDG_STATE_HOME", &state)
        .env("NOKO_GDOCS_TEST_LOOPBACK", server.uri())
        .env("NOKO_GOOGLE_DOCS_OAUTH_CLIENT_JSON", r#"{"installed":{"client_id":"fixture","auth_uri":"https://accounts.google.com/o/oauth2/v2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:12345/callback"]}}"#)
        .args(["document", "get", "--document-id", "fixture"]).output().unwrap();
    assert!(output.status.success(), "{output:?}");
    assert!(String::from_utf8_lossy(&output.stdout).contains("fixture"));
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0].url.path(), "/token");
    assert_eq!(requests[1].url.path(), "/v1/documents/fixture");
    assert!(String::from_utf8_lossy(&requests[0].body).contains("grant_type=refresh_token"));
}

#[test]
fn reader_rejects_base_url_override() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args([
            "document",
            "get",
            "--document-id",
            "synthetic",
            "--base-url",
            "http://localhost",
        ])
        .output()
        .expect("run reader");
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stdout).contains("INVALID_ARGUMENT"));
}

#[test]
fn catalog_commands_are_accepted_for_dry_run() {
    let home = tempfile::tempdir().expect("temporary home");
    for command in catalog::commands(DocProduct::Docs, DocRole::Reader) {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(command.split_whitespace())
            .args(["--document-id", "synthetic"])
            .arg("--dry-run")
            .output()
            .expect("run reader");
        assert!(output.status.success(), "{command}: {:?}", output);
        assert!(
            String::from_utf8_lossy(&output.stdout).contains("dryRun"),
            "{command}"
        );
    }
}

#[test]
fn dry_run_rejects_missing_required_id() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["document", "get", "--dry-run"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
}

#[test]
fn catalog_writer_commands_are_denied() {
    let home = tempfile::tempdir().expect("temporary home");
    for command in catalog::commands(DocProduct::Docs, DocRole::Writer) {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(command.split_whitespace())
            .arg("--dry-run")
            .output()
            .expect("run reader");
        assert_eq!(output.status.code(), Some(2), "{command}");
        assert!(
            String::from_utf8_lossy(&output.stdout).contains("FORBIDDEN_COMMAND"),
            "{command}"
        );
    }
}

#[test]
fn missing_credentials_require_authentication() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("XDG_STATE_HOME", home.path().join("state"))
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["document", "get"])
        .output()
        .expect("run reader");
    assert_eq!(output.status.code(), Some(4), "{output:?}");
    assert!(String::from_utf8_lossy(&output.stdout).contains("AUTH_REQUIRED"));
}

#[test]
fn unsupported_base_url_is_rejected_without_dispatch() {
    let home = tempfile::tempdir().expect("temporary home");
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("listener");
    listener
        .set_nonblocking(true)
        .expect("nonblocking listener");
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["document", "get", "--document-id", "fixture"])
        .args(["--base-url", &origin])
        .output()
        .expect("execute Google binary");
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stdout).contains("INVALID_ARGUMENT"),
        "{output:?}"
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("--base-url"));
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
}
