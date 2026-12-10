use std::{
    io::{Read, Write},
    net::{Ipv4Addr, TcpListener},
    process::{Command, Output},
    thread,
    time::{Duration, Instant},
};

fn command(home: &std::path::Path) -> Command {
    let mut cmd = Command::new(BINARY);
    cmd.env_clear().env("HOME", home).env("NOKO_STATE_DIR", home.join("state")).env("XDG_CONFIG_HOME", home).env("XDG_STATE_HOME", home);
    cmd
}

fn query(home: &std::path::Path, document: &str, variables: Option<&str>, credential: bool, origin: Option<&str>) -> Output {
    let mut cmd = command(home);
    cmd.args(["graphql", "query", document]);
    if let Some(variables) = variables { cmd.args(["--variables", variables]); }
    if credential { cmd.env("NOKO_GMAIL_ACCESS_TOKEN", "synthetic-test-token"); }
    if let Some(origin) = origin { cmd.env("NOKO_GMAIL_TEST_API_ORIGIN", origin); }
    cmd.output().expect("run Gmail binary")
}

fn output_text(output: &Output) -> String {
    format!("stdout: {}\nstderr: {}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr))
}

#[test]
fn help_needs_no_credentials() {
    let home = tempfile::tempdir().unwrap();
    let output = command(home.path()).arg("--help").output().unwrap();
    assert!(output.status.success(), "{}", output_text(&output));
    let text = output_text(&output);
    assert!(text.contains("noko-gmail-"));
    assert!(!text.to_ascii_lowercase().contains("gateway"));
}

#[test]
fn missing_credentials_are_reported() {
    let home = tempfile::tempdir().unwrap();
    let output = query(home.path(), "{ message(id: \"abc\") }", None, false, None);
    assert_eq!(output.status.code(), Some(3), "{}", output_text(&output));
}

#[test]
fn denied_tier_is_checked_before_credentials() {
    let home = tempfile::tempdir().unwrap();
    let document = match TIER {
        "reader" => "mutation($mail: JSON!) { createDraft(mail: $mail) }",
        "sender" => "mutation($label: JSON!) { createLabel(label: $label) }",
        _ => "mutation($mail: JSON!) { sendMessage(mail: $mail) }",
    };
    let vars = if TIER == "sender" { r#"{"label":{"name":"test"}}"# } else { r#"{"mail":{"from":"a@example.invalid","to":["b@example.invalid"],"subject":"test","text":"hello"}}"# };
    let output = query(home.path(), document, Some(vars), false, None);
    assert_eq!(output.status.code(), Some(5), "{}", output_text(&output));
    assert!(output_text(&output).contains("CAPABILITY_DENIED"), "{}", output_text(&output));
}

fn loopback_query(document: &str, variables: Option<&str>, expected_request: &str) {
    loopback_query_with_stored(document, variables, expected_request, false);
}

fn loopback_query_with_stored(document: &str, variables: Option<&str>, expected_request: &str, stored: bool) {
    let home = tempfile::tempdir().unwrap();
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let expected = expected_request.to_owned();
    let server = thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(60);
        let mut stream = loop {
            match listener.accept() {
                Ok((stream, _)) => break stream,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock && Instant::now() < deadline => thread::sleep(Duration::from_millis(10)),
                Err(error) => panic!("loopback accept failed: {error}"),
            }
        };
        stream.set_nonblocking(false).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut bytes = Vec::new();
        while !bytes.ends_with(b"\r\n\r\n") && bytes.len() < 16384 {
            let mut byte = [0];
            stream.read_exact(&mut byte).unwrap();
            bytes.push(byte[0]);
        }
        let request = String::from_utf8(bytes).unwrap();
        let content_length = request.lines().find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("content-length").then(|| value.trim().parse::<usize>().unwrap())
        }).unwrap_or(0);
        let mut body_bytes = vec![0; content_length];
        stream.read_exact(&mut body_bytes).unwrap();
        assert!(request.starts_with(&expected), "unexpected request: {request}");
        assert!(request.to_ascii_lowercase().contains("authorization: bearer synthetic-test-token\r\n"));
        let body = r#"{"id":"mock-id","threadId":"mock-thread","messages":[]}"#;
        write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
    });
    let output = if stored {
        use std::os::unix::fs::PermissionsExt;
        let canonical_home = home.path().canonicalize().unwrap();
        let profile = canonical_home.join("noko-gmail/providers").join(TIER).join("gmail-personal");
        std::fs::create_dir_all(&profile).unwrap();
        std::fs::set_permissions(&profile, std::fs::Permissions::from_mode(0o700)).unwrap();
        let token_path = profile.join("token.json");
        std::fs::write(&token_path, r#"{"access_token":"synthetic-test-token","refresh_token":"synthetic-refresh","expires_at":4102444800}"#).unwrap();
        std::fs::set_permissions(&token_path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let mut cmd = command(&canonical_home);
        cmd.args(["graphql", "query", document]);
        if let Some(variables) = variables { cmd.args(["--variables", variables]); }
        cmd.env("NOKO_GMAIL_TEST_API_ORIGIN", &origin);
        cmd.env("NOKO_GMAIL_OAUTH_CLIENT_JSON", r#"{"installed":{"client_id":"fixture","auth_uri":"https://accounts.google.com/o/oauth2/v2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:50000/callback"]}}"#);
        let output = cmd.output().expect("run Gmail binary");
        for name in [".token.json.journal", ".token.json.new", ".token.json.old"] {
            assert!(!profile.join(name).exists(), "unexpected temporary file: {name}");
        }
        output
    } else {
        query(home.path(), document, variables, true, Some(&origin))
    };
    let server_result = server.join();
    assert!(output.status.success(), "{}", output_text(&output));
    server_result.expect("mock server");
    assert!(output_text(&output).contains("mock-id"), "{}", output_text(&output));
}

#[test]
fn read_uses_loopback_mock() {
    loopback_query("{ message(id: \"abc\") }", None, "GET /gmail/v1/users/me/messages/abc");
}

#[test]
fn tier_operation_uses_loopback_mock() {
    let mail = r#"{"mail":{"from":"a@example.invalid","to":["b@example.invalid"],"subject":"test","text":"hello"}}"#;
    match TIER {
        "draft" => loopback_query("mutation($mail: JSON!) { createDraft(mail: $mail) }", Some(mail), "POST /gmail/v1/users/me/drafts"),
        "sender" => loopback_query("mutation($mail: JSON!) { sendMessage(mail: $mail) }", Some(mail), "POST /gmail/v1/users/me/messages/send"),
        "threads" => loopback_query("mutation($label: JSON!) { createLabel(label: $label) }", Some(r#"{"label":{"name":"test"}}"#), "POST /gmail/v1/users/me/labels"),
        "message-box" => loopback_query("mutation { importMessage(raw: \"U3ViamVjdDogdGVzdA0KDQpib2R5\") }", None, "POST /gmail/v1/users/me/messages/import"),
        "reader" => (),
        _ => unreachable!(),
    }
}

#[test]
fn profile_uses_loopback_mock() {
    loopback_query("{ profile }", None, "GET /gmail/v1/users/me/profile");
}

#[test]
fn labels_use_loopback_mock() {
    loopback_query("{ labels }", None, "GET /gmail/v1/users/me/labels");
}

#[test]
fn thread_uses_loopback_mock() {
    loopback_query("{ thread(id: \"abc\") }", None, "GET /gmail/v1/users/me/threads/abc?");
}

#[test]
fn threads_use_loopback_mock() {
    loopback_query("{ threads(first: 2, after: \"next\", q: \"test\") }", None, "GET /gmail/v1/users/me/threads?maxResults=2&pageToken=next&q=test");
}

#[test]
fn attachment_uses_loopback_mock() {
    loopback_query("{ attachment(messageId: \"abc\", id: \"def\") }", None, "GET /gmail/v1/users/me/messages/abc/attachments/def");
}

#[test]
fn stored_role_credential_uses_loopback_mock() {
    loopback_query_with_stored("{ message(id: \"abc\") }", None, "GET /gmail/v1/users/me/messages/abc", true);
}
