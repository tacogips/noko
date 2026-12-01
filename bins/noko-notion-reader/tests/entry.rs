use std::{
    io::{Read, Write},
    net::{Ipv4Addr, SocketAddr, TcpListener, TcpStream},
    process::{Child, Command, Stdio},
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
    for (args, event, expected) in cases {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko-notion-reader"));
        command.env_clear().args(args);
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
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let address = listener.local_addr().unwrap();
    drop(listener);
    let mut server = ReaderServer(
        Command::new(env!("CARGO_BIN_EXE_noko-notion-reader"))
            .env_clear()
            .env(
                "NOTION_GATEWAY_SERVER_TOKEN",
                "synthetic-notion-server-token",
            )
            .args(["serve", "--port", &address.port().to_string()])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("start the Notion reader executable"),
    );

    let deadline = Instant::now() + Duration::from_secs(10);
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
