//! Credential store failures are 503; only a checked, invalid credential is 401.

use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf};

use noko_server::api_keys::ApiKeyError;

use super::*;

fn key_file(fixture: &Fixture) -> PathBuf {
    fixture
        ._temp
        .path()
        .canonicalize()
        .unwrap()
        .join(".noko/nokoapp/api-auth/api-keys.json")
}

fn unknown_key() -> String {
    format!("noko_{}", "A".repeat(43))
}

fn assert_unavailable(
    fixture: &Fixture,
    (status, response): (u16, String),
    code: &str,
    secret: &str,
) {
    assert_eq!(status, 503, "{response}");
    let (head, body) = response.split_once("\r\n\r\n").unwrap();
    assert_eq!(body, format!("{{\"error\":\"{code}\"}}"));
    let head = head.to_ascii_lowercase();
    assert!(head.contains("cache-control: no-store"));
    assert!(!head.contains("x-noko-server-id"));
    assert!(!response.contains(secret));
    let home = fixture._temp.path().canonicalize().unwrap();
    assert!(!response.contains(home.to_str().unwrap()));
}

/// Check each HTTP path that verifies a client key while the store is broken.
async fn assert_client_paths_unavailable(fixture: &Fixture, token: &str) {
    let unknown = unknown_key();
    for (path, bearer) in [
        ("/graphql", token),
        ("/graphql", unknown.as_str()),
        (SCOPED, token),
        ("/api/v1/plugin/install", token),
    ] {
        let reply = fixture.post(path, Some(bearer), None, GRAPHQL).await;
        assert_unavailable(fixture, reply, "api_auth_unavailable", bearer);
    }
    // A token that cannot be a key is rejected without consulting the store.
    for path in ["/graphql", SCOPED] {
        let (status, _) = fixture
            .post(path, Some("ordinary-fixture"), None, GRAPHQL)
            .await;
        assert_eq!(status, 401, "{path}");
    }
    assert!(fixture.graph.seen.lock().unwrap().is_none());
    assert_eq!(fixture.additional.calls.load(Ordering::Relaxed), 0);
    assert_eq!(fixture.plugins.calls.load(Ordering::Relaxed), 0);

    // Plugin invocations do not depend on the client key store.
    let plugin = fixture.issue_plugin(true, Duration::from_secs(30));
    let read = r#"{"query":"{ plugin(id:\"fixture\") { id } }"}"#;
    let (status, _) = fixture
        .post("/graphql", Some(plugin.token().expose_secret()), None, read)
        .await;
    assert_eq!(status, 200);
}

#[tokio::test]
async fn corrupt_key_store_is_service_unavailable() {
    let fixture = Fixture::start().await;
    let client = fixture.issue_client(KeyPurpose::Client, None);
    fs::write(key_file(&fixture), b"{not-json").unwrap();
    assert!(matches!(
        fixture
            .keys
            .verify(&client.token, KeyPurpose::Client, None, fixture.clock.now()),
        Err(ApiKeyError::Corrupt)
    ));
    assert_client_paths_unavailable(&fixture, &client.token).await;
    fixture.finish().await;
}

#[tokio::test]
async fn unavailable_key_store_is_503_and_a_healthy_store_still_answers_401() {
    let fixture = Fixture::start().await;
    let client = fixture.issue_client(KeyPurpose::Client, None);
    // A key file readable by others violates the private-store policy.
    let file = key_file(&fixture);
    fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(matches!(
        fixture
            .keys
            .verify(&client.token, KeyPurpose::Client, None, fixture.clock.now()),
        Err(ApiKeyError::Unavailable)
    ));
    assert_client_paths_unavailable(&fixture, &client.token).await;

    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    for path in ["/graphql", SCOPED] {
        let (status, _) = fixture
            .post(path, Some(&unknown_key()), None, GRAPHQL)
            .await;
        assert_eq!(status, 401, "{path}");
    }
    let (status, _) = fixture
        .post("/graphql", Some(&client.token), None, GRAPHQL)
        .await;
    assert_eq!(status, 200);
    fixture.finish().await;
}

#[tokio::test]
async fn corrupt_browser_session_store_is_service_unavailable() {
    let fixture = Fixture::start().await;
    let session = enroll_browser(&fixture);
    let store = fixture
        ._temp
        .path()
        .canonicalize()
        .unwrap()
        .join(".noko/web-auth/credentials.json");
    assert!(store.is_file());
    fs::write(store, b"{not-json").unwrap();
    let reply = fixture
        .post("/graphql", None, Some(&session.token), GRAPHQL)
        .await;
    assert_unavailable(&fixture, reply, "web_auth_unavailable", &session.token);
    // A cookie with no server-side session is still an invalid credential.
    let unknown = "A".repeat(43);
    let (status, _) = fixture
        .post("/graphql", None, Some(&unknown), GRAPHQL)
        .await;
    assert_eq!(status, 401);
    assert!(fixture.graph.seen.lock().unwrap().is_none());
    fixture.finish().await;
}
