use std::{
    io::{BufRead, BufReader, Read, Write},
    net::{SocketAddr, TcpStream},
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

use serde_json::{Value, json};

#[test]
fn reader_process_validates_commands_before_provider_dispatch() {
    let cases = [
        (
            vec!["findChildPage", r#"{"parentId":"synthetic-page"}"#],
            None,
            json!({"ok": false, "data": null, "errors": [{"message": "missing title"}]}),
        ),
        (
            vec!["createPage", "{}"],
            None,
            json!({"ok": false, "data": null, "errors": [{"message": "CAPABILITY_DENIED"}]}),
        ),
        (
            vec![],
            Some(r#"{"config":{"queryTemplate":"{ downloadBlockImage }"}}"#),
            json!({"data": null, "errors": [{"message": "missing id"}], "extensions": {}}),
        ),
    ];
    let home = tempfile::tempdir().unwrap();
    for (args, event, expected) in cases {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko-notion-reader"));
        command
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(args);
        if let Some(event) = event {
            command.env("NOKO_PLUGIN_EVENT_JSON", event);
        }

        let output = command.output().expect("run the Notion reader executable");
        assert_eq!(output.status.code(), Some(2));
        assert!(output.stderr.is_empty());
        let response: Value = serde_json::from_slice(&output.stdout).expect("read command JSON");
        assert_eq!(response, expected);
    }
}

struct ReaderServer(Child);

impl Drop for ReaderServer {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn query(mut stream: TcpStream, address: SocketAddr, auth: &str) -> String {
    let body = r#"{"query":"{ downloadBlockImage }"}"#;
    stream
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    stream
        .set_write_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    write!(
        stream,
        "POST /graphql HTTP/1.1\r\nHost: {address}\r\n{auth}Content-Length: {}\r\n\r\n{body}",
        body.len()
    )
    .unwrap();
    let mut response = String::new();
    stream.take(4096).read_to_string(&mut response).unwrap();
    response
}

#[test]
fn reader_process_serves_authenticated_loopback_graphql() {
    let home = tempfile::tempdir().unwrap();
    let mut server = ReaderServer(
        Command::new(env!("CARGO_BIN_EXE_noko-notion-reader"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env(
                "NOTION_GATEWAY_SERVER_TOKEN",
                "synthetic-notion-server-token",
            )
            .args(["serve", "--port", "0"])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("start the Notion reader executable"),
    );

    let stdout = server.0.stdout.take().unwrap();
    let (sender, receiver) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut line = String::new();
        let result = BufReader::new(stdout).read_line(&mut line).map(|_| line);
        let _ = sender.send(result);
    });
    let line = receiver
        .recv_timeout(Duration::from_secs(60))
        .expect("reader did not report its bound address")
        .expect("read reader bound address");
    let address: SocketAddr = line.trim().parse().expect("reader bound address");

    let deadline = Instant::now() + Duration::from_secs(60);
    let stream = loop {
        assert!(
            server.0.try_wait().unwrap().is_none(),
            "reader exited before serving"
        );
        if let Ok(stream) = TcpStream::connect_timeout(&address, Duration::from_millis(50)) {
            break stream;
        }
        assert!(Instant::now() < deadline, "reader did not start serving");
        thread::sleep(Duration::from_millis(20));
    };

    let denied = query(stream, address, "");
    assert!(denied.starts_with("HTTP/1.1 401 "));
    let accepted = query(
        TcpStream::connect_timeout(&address, Duration::from_secs(1)).unwrap(),
        address,
        "Authorization: Bearer synthetic-notion-server-token\r\n",
    );
    assert!(accepted.starts_with("HTTP/1.1 200 "));
    let (_, body) = accepted.split_once("\r\n\r\n").unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(body).unwrap(),
        json!({"data": null, "errors": [{"message": "missing id"}], "extensions": {}})
    );
}

#[test]
fn redaction_failure_exits_two_without_output() {
    let home = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko-notion-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOTION_API_KEY", "null")
        .args(["findChildPage", r#"{"parentId":"synthetic-page"}"#])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert!(String::from_utf8_lossy(&output.stderr).contains("response redaction failed"));
}
