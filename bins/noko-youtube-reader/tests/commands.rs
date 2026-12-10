use std::io::Write;
use std::process::{Command, Stdio};

#[test]
fn collect_and_auth_commands_reach_their_handlers() {
    let directory = tempfile::tempdir().unwrap();
    for args in [
        vec!["collect"],
        vec!["auth", "login", "--no-open"],
        vec!["auth", "status"],
        vec!["auth", "refresh"],
        vec!["auth", "logout"],
    ] {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko-youtube-reader"));
        command
            .args(&args)
            .env_clear()
            .env("HOME", directory.path())
            .env("NOKO_YOUTUBE_AUTH_DIR", directory.path().join("auth"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let mut child = command.spawn().unwrap();
        child.stdin.take().unwrap().write_all(b"{}").unwrap();
        let output = child.wait_with_output().unwrap();
        let combined = format!(
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(
            !combined.contains("not implemented"),
            "{args:?}: {combined}"
        );
    }
}

#[test]
fn collect_only_uses_allowlisted_credentials() {
    let directory = tempfile::tempdir().unwrap();
    let auth_dir = std::fs::canonicalize(directory.path())
        .unwrap()
        .join("auth");
    let store = noko_plugin_youtube_core::store::TokenStore::new(&auth_dir);
    store.write(br#"{"access_token":"saved","refresh_token":"saved-refresh","expires_at":"2000-01-01T00:00:00Z"}"#).unwrap();

    for (credentials, expected) in [
        (None, "access token is required"),
        (
            Some(("YOUTUBE_GATEWAY_ACCESS_TOKEN", "direct")),
            "collection request failed",
        ),
        (
            Some((
                "YOUTUBE_GATEWAY_TOKEN_STORE_JSON",
                r#"{"access_token":"supplied","scope":"https://www.googleapis.com/auth/youtube.readonly"}"#,
            )),
            "collection request failed",
        ),
    ] {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko-youtube-reader"));
        command
            .arg("collect")
            .env_clear()
            .env("HOME", directory.path())
            .env("NOKO_YOUTUBE_AUTH_DIR", &auth_dir)
            .env("YOUTUBE_GATEWAY_CLIENT_ID", "synthetic-client")
            .env("YOUTUBE_GATEWAY_CLIENT_SECRET", "synthetic-secret")
            .stdin(Stdio::piped())
            .stderr(Stdio::piped());
        if let Some((key, value)) = credentials {
            command.env(key, value);
        }
        let mut child = command.spawn().unwrap();
        // Invalid options fail after token resolution and before any API call.
        child.stdin.take().unwrap().write_all(b"{}").unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(!output.status.success());
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(stderr.contains(expected), "{stderr}");
    }
}

#[test]
fn rejects_write_scope_and_saved_write_token() {
    let directory = tempfile::tempdir().unwrap();
    let auth_dir = std::fs::canonicalize(directory.path())
        .unwrap()
        .join("auth");
    let store = noko_plugin_youtube_core::store::TokenStore::new(&auth_dir);
    store.write(br#"{"access_token":"synthetic","scope":"https://www.googleapis.com/auth/youtube.force-ssl"}"#).unwrap();
    let run = |args: &[&str]| {
        std::process::Command::new(env!("CARGO_BIN_EXE_noko-youtube-reader"))
            .args(args)
            .env_clear()
            .env("HOME", directory.path())
            .env("NOKO_YOUTUBE_AUTH_DIR", &auth_dir)
            .output()
            .unwrap()
    };
    assert_eq!(
        run(&["auth", "login", "--scope", "force-ssl"])
            .status
            .code(),
        Some(2)
    );
    let output = run(&["videos", "--id", "synthetic"]);
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("exceed readonly"));
}

#[test]
fn rejects_supplied_json_without_readonly_scope() {
    for credential in [
        r#"{"access_token":"synthetic"}"#,
        r#"{"access_token":"synthetic","scopes":["https://www.googleapis.com/auth/youtube.force-ssl"]}"#,
    ] {
        for args in [&["videos", "--id", "synthetic"][..], &["collect"][..]] {
            let output = Command::new(env!("CARGO_BIN_EXE_noko-youtube-reader"))
                .args(args)
                .env_clear()
                .env("YOUTUBE_GATEWAY_TOKEN_STORE_JSON", credential)
                .stdin(Stdio::null())
                .output()
                .unwrap();
            assert!(!output.status.success());
            let stderr = String::from_utf8_lossy(&output.stderr);
            assert!(stderr.contains("scope"), "{stderr}");
        }
    }
}
