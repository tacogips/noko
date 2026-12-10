use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use noko_parity::mocks::egress_recorder::EgressRecorder;
use serde_json::Value;

static SEQUENCE: AtomicUsize = AtomicUsize::new(0);

struct TestDir(PathBuf);
impl TestDir {
    fn new() -> Self {
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../../target/parity-mock-tests")
            .join(format!(
                "{}-{}",
                std::process::id(),
                SEQUENCE.fetch_add(1, Ordering::Relaxed)
            ));
        fs::create_dir_all(&path).expect("create fixture directory");
        Self(path)
    }
}
impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn proxy_request(address: std::net::SocketAddr, destination: &str) -> TcpStream {
    let mut stream = TcpStream::connect(address).expect("connect to proxy");
    stream
        .set_read_timeout(Some(Duration::from_secs(3)))
        .expect("set read timeout");
    write!(
        stream,
        "CONNECT {destination} HTTP/1.1\r\nHost: {destination}\r\n\r\n"
    )
    .expect("write CONNECT");
    stream
}

#[test]
fn egress_refuses_non_loopback_and_logs_attempt() {
    let dir = TestDir::new();
    let log = dir.0.join("egress.jsonl");
    let proxy = EgressRecorder::start(&log).expect("start recorder");
    let mut stream = proxy_request(proxy.address(), "example.invalid:443");
    let mut response = String::new();
    stream
        .read_to_string(&mut response)
        .expect("read rejection");
    assert!(response.starts_with("HTTP/1.1 403"));
    let record: Value =
        serde_json::from_str(fs::read_to_string(log).expect("read log").trim()).expect("parse log");
    assert_eq!(record["method"], "CONNECT");
    assert_eq!(record["destination"], "example.invalid:443");
    assert_eq!(record["allowed"], false);
}

/// Regression: the recorder listens non-blocking; on macOS/BSD an accepted
/// stream inherits O_NONBLOCK, so a request that arrives after accept must
/// still be read with a blocking read (not fail with EAGAIN).
#[test]
fn egress_accepted_stream_blocks_for_a_late_request() {
    let dir = TestDir::new();
    let log = dir.0.join("egress.jsonl");
    let (ready_tx, ready_rx) = std::sync::mpsc::sync_channel(1);
    let proxy = EgressRecorder::start_with_read_ready(&log, ready_tx).expect("start recorder");
    let mut stream = TcpStream::connect(proxy.address()).expect("connect to proxy");
    stream
        .set_read_timeout(Some(Duration::from_secs(3)))
        .expect("set read timeout");
    ready_rx
        .recv_timeout(Duration::from_secs(2))
        .expect("read ready");
    std::thread::sleep(Duration::from_millis(400));
    write!(
        stream,
        "CONNECT example.invalid:443 HTTP/1.1\r\nHost: example.invalid:443\r\n\r\n"
    )
    .expect("write late CONNECT");
    let mut response = String::new();
    stream
        .read_to_string(&mut response)
        .expect("read rejection");
    assert!(response.starts_with("HTTP/1.1 403"), "{response:?}");
}

#[test]
fn egress_idle_drop_is_prompt() {
    let dir = TestDir::new();
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    let proxy = EgressRecorder::start_with_read_ready(dir.0.join("idle.log"), tx).unwrap();
    let _stream = TcpStream::connect(proxy.address()).unwrap();
    rx.recv_timeout(Duration::from_secs(2)).unwrap();
    let started = std::time::Instant::now();
    drop(proxy);
    assert!(started.elapsed() < Duration::from_secs(1));
}

#[test]
fn egress_tunnels_loopback_and_records_success() {
    let dir = TestDir::new();
    let log = dir.0.join("egress.jsonl");
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind echo listener");
    let address = listener.local_addr().expect("echo address");
    let echo = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().expect("accept echo");
        let mut bytes = [0; 4];
        stream.read_exact(&mut bytes).expect("read echo");
        stream.write_all(&bytes).expect("write echo");
    });
    let proxy = EgressRecorder::start(&log).expect("start recorder");
    let mut stream = proxy_request(proxy.address(), &address.to_string());
    let mut headers = Vec::new();
    loop {
        let mut byte = [0];
        stream.read_exact(&mut byte).expect("read CONNECT response");
        headers.push(byte[0]);
        if headers.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    assert!(headers.starts_with(b"HTTP/1.1 200"));
    stream.write_all(b"ping").expect("write tunnel");
    let mut echoed = [0; 4];
    stream.read_exact(&mut echoed).expect("read tunnel");
    assert_eq!(&echoed, b"ping");
    drop(stream);
    echo.join().expect("echo thread");
    let record: Value =
        serde_json::from_str(fs::read_to_string(log).expect("read log").trim()).expect("parse log");
    assert_eq!(record["allowed"], true);
}

use noko_parity::mocks::http::{HttpMock, Route, ScriptedResponse};

fn http_request(address: std::net::SocketAddr, request: &[u8]) -> Vec<u8> {
    let mut stream = TcpStream::connect(address).expect("connect to mock");
    stream
        .set_read_timeout(Some(Duration::from_secs(3)))
        .expect("set read timeout");
    stream.write_all(request).expect("send request");
    let mut response = Vec::new();
    stream.read_to_end(&mut response).expect("read response");
    response
}

#[test]
fn http_scripts_faults_in_order_and_redacts_trace() {
    let dir = TestDir::new();
    let trace = dir.0.join("http.jsonl");
    let server = HttpMock::start(
        vec![Route {
            method: "POST".into(),
            path: "/synthetic".into(),
            responses: vec![
                ScriptedResponse {
                    status: 503,
                    body: b"retry".to_vec(),
                    ..Default::default()
                },
                ScriptedResponse {
                    status: 302,
                    redirect: Some("/next".into()),
                    delay: Duration::from_millis(30),
                    ..Default::default()
                },
                ScriptedResponse {
                    body: b"abcdef".to_vec(),
                    truncate_at: Some(3),
                    ..Default::default()
                },
            ],
        }],
        &trace,
    )
    .expect("start HTTP mock");
    let request = b"POST /synthetic?mode=invented HTTP/1.1\r\nHost: localhost\r\nAuthorization: invented-secret\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc";
    let first = http_request(server.address(), request);
    assert!(first.starts_with(b"HTTP/1.1 503"));
    assert!(first.ends_with(b"retry"));
    let before = std::time::Instant::now();
    let second = http_request(server.address(), request);
    assert!(before.elapsed() >= Duration::from_millis(25));
    assert!(second.starts_with(b"HTTP/1.1 302"));
    assert!(
        String::from_utf8_lossy(&second)
            .to_ascii_lowercase()
            .contains("location: /next")
    );
    let third = http_request(server.address(), request);
    assert!(third.ends_with(b"abc"));
    assert!(!third.ends_with(b"abcdef"));
    let entries = fs::read_to_string(trace).expect("read trace");
    assert!(!entries.contains("invented-secret"));
    let records: Vec<Value> = entries
        .lines()
        .map(|line| serde_json::from_str(line).expect("parse trace"))
        .collect();
    assert_eq!(records.len(), 3);
    assert_eq!(records[0]["method"], "POST");
    assert_eq!(records[0]["path"], "/synthetic");
    assert_eq!(records[0]["query"], "mode=invented");
    assert_eq!(
        records[0]["body_digest"],
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
}

#[cfg(unix)]
#[test]
fn opencode_without_models_accepts_model_selection() {
    use noko_parity::mocks::acp_agent::{AcpScript, AcpShape, install_agent};
    use std::process::{Command, Stdio};
    let dir = TestDir::new();
    let path = dir.0.join("opencode-no-model");
    install_agent(
        &path,
        AcpShape::OpenCode,
        &AcpScript {
            text: "response".into(),
            model: None,
            request_permission: false,
            wait_for_cancel: false,
        },
    )
    .expect("install agent");
    let mut child = Command::new(path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    writeln!(
        stdin,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\"}}"
    )
    .unwrap();
    writeln!(stdin, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/set_model\",\"params\":{{\"modelId\":\"selected\"}}}}").unwrap();
    drop(stdin);
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success());
    let records: Vec<Value> = std::str::from_utf8(&output.stdout)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert!(records[0]["result"].get("models").is_none());
    assert_eq!(records[1]["result"], serde_json::json!({}));
}

#[cfg(unix)]
#[test]
fn acp_agents_advertise_models_send_text_and_handle_denial_and_cancel() {
    use noko_parity::mocks::acp_agent::{AcpScript, AcpShape, install_agent};
    use std::process::{Command, Stdio};
    let dir = TestDir::new();
    for (name, shape) in [
        ("cursor", AcpShape::Cursor),
        ("kiro", AcpShape::Kiro),
        ("opencode", AcpShape::OpenCode),
    ] {
        for (denial, cancel) in [(false, false), (true, false), (false, true)] {
            let path = dir.0.join(format!("{name}-{denial}-{cancel}"));
            install_agent(
                &path,
                shape,
                &AcpScript {
                    text: "invented response".into(),
                    model: Some("invented-model".into()),
                    request_permission: denial,
                    wait_for_cancel: cancel,
                },
            )
            .expect("install agent");
            let mut child = Command::new(path)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .expect("start agent");
            let mut stdin = child.stdin.take().expect("agent stdin");
            writeln!(
                stdin,
                "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}}"
            )
            .unwrap();
            writeln!(
                stdin,
                "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\"}}"
            )
            .unwrap();
            writeln!(
                stdin,
                "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\"}}"
            )
            .unwrap();
            if denial {
                writeln!(stdin, "{{\"jsonrpc\":\"2.0\",\"id\":71001,\"result\":{{\"outcome\":{{\"outcome\":\"selected\",\"optionId\":\"deny\"}}}}}}").unwrap();
            } else if cancel {
                writeln!(
                    stdin,
                    "{{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\"}}"
                )
                .unwrap();
            }
            drop(stdin);
            let output = child.wait_with_output().expect("wait for agent");
            assert!(output.status.success());
            let output = String::from_utf8(output.stdout).expect("UTF-8 agent output");
            let records: Vec<Value> = output
                .lines()
                .map(|line| serde_json::from_str(line).expect("JSON-RPC"))
                .collect();
            assert_eq!(
                records[0]["result"]["agentInfo"]["name"],
                format!("synthetic-{name}")
            );
            assert_eq!(
                records[1]["result"]["models"]["currentModelId"],
                "invented-model"
            );
            if denial {
                assert_eq!(records[2]["method"], "session/request_permission");
                assert_eq!(records[3]["result"]["stopReason"], "refusal");
            } else if cancel {
                assert_eq!(records[2]["result"]["stopReason"], "cancelled");
            } else {
                assert_eq!(
                    records[2]["params"]["update"]["content"]["text"],
                    "invented response"
                );
                assert_eq!(records[3]["result"]["stopReason"], "end_turn");
            }
        }
    }
}

#[cfg(unix)]
#[test]
fn shims_log_deny_and_local_git_remote() {
    use noko_parity::mocks::shims::{ShimAction, install_shim};
    use std::process::Command;
    let dir = TestDir::new();
    let log = dir.0.join("exec.jsonl");
    let denied = dir.0.join("container");
    install_shim(&denied, &log, &ShimAction::Deny).expect("install deny shim");
    assert_eq!(
        Command::new(denied).arg("run").status().unwrap().code(),
        Some(126)
    );
    let git = PathBuf::from("/usr/bin/git");
    let bare = dir.0.join("remote.git");
    assert!(
        Command::new(&git)
            .args(["init", "--bare"])
            .arg(&bare)
            .output()
            .unwrap()
            .status
            .success()
    );
    let work = dir.0.join("work");
    assert!(
        Command::new(&git)
            .arg("init")
            .arg(&work)
            .output()
            .unwrap()
            .status
            .success()
    );
    let shim = dir.0.join("git");
    install_shim(
        &shim,
        &log,
        &ShimAction::GitLocal {
            git,
            bare_remote: bare.clone(),
        },
    )
    .expect("install git shim");
    assert!(
        Command::new(&shim)
            .current_dir(&work)
            .args(["remote", "add", "origin", "invented"])
            .output()
            .unwrap()
            .status
            .success()
    );
    let result = Command::new(&shim)
        .current_dir(&work)
        .args(["remote", "-v"])
        .output()
        .unwrap();
    assert!(result.status.success());
    assert!(String::from_utf8_lossy(&result.stdout).contains(bare.to_str().unwrap()));
    let records = fs::read_to_string(log).unwrap();
    let records: Vec<Value> = records
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(records.len(), 3);
    assert_eq!(records[0]["executable"], "container");
    assert_eq!(records[1]["args"][0], "remote");
    // A Git rewrite must not bypass the local destination check. The replacement
    // is also a local path, so this regression cannot contact the network.
    let rewritten = dir.0.join("different.git");
    assert!(
        Command::new("/usr/bin/git")
            .current_dir(&work)
            .args([
                "config",
                &format!("url.{}.pushInsteadOf", rewritten.display()),
                bare.to_str().unwrap()
            ])
            .output()
            .unwrap()
            .status
            .success()
    );
    let rejected = Command::new(&shim)
        .current_dir(&work)
        .args(["push", "origin", "HEAD"])
        .output()
        .unwrap();
    assert!(!rejected.status.success());
    assert!(String::from_utf8_lossy(&rejected.stderr).contains("rejected nonlocal remote"));
}

#[test]
fn declared_mock_starts_named_service_and_captures_trace() {
    use noko_parity::mocks::declared::{DeclaredMocks, MockResponse, MockRoute, MockSpec};
    let dir = TestDir::new();
    let trace = dir.0.join("declared.jsonl");
    let specs = vec![MockSpec {
        name: "vendor".into(),
        routes: vec![MockRoute {
            method: "GET".into(),
            path: "/resource".into(),
            responses: vec![MockResponse {
                status: 200,
                body: "synthetic".into(),
                delay_ms: 0,
                truncate_at: None,
                redirect: None,
            }],
        }],
    }];
    let mocks = DeclaredMocks::start(&specs, &trace).expect("start declared mock");
    let address = mocks.urls()["vendor"]
        .strip_prefix("http://")
        .unwrap()
        .parse()
        .unwrap();
    let response = http_request(
        address,
        b"GET /resource HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    );
    assert!(response.ends_with(b"synthetic"));
    let entry: Value = serde_json::from_str(fs::read_to_string(trace).unwrap().trim()).unwrap();
    assert_eq!(entry["path"], "/resource");
    assert!(
        DeclaredMocks::start(
            &[specs[0].clone(), specs[0].clone()],
            &dir.0.join("duplicate.jsonl")
        )
        .is_err()
    );
}

#[test]
fn egress_forwards_http_loopback_and_refuses_external_requests() {
    let dir = TestDir::new();
    let log = dir.0.join("http-egress.jsonl");
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut bytes = [0; 2048];
        let mut received = Vec::new();
        while !received.ends_with(b"payload") {
            let n = stream.read(&mut bytes).unwrap();
            assert!(n > 0);
            received.extend_from_slice(&bytes[..n]);
        }
        let request = String::from_utf8_lossy(&received);
        assert!(request.starts_with("POST /v1?q=1 HTTP/1.1\r\n"));
        assert!(request.contains("payload"));
        assert!(!request.contains("Proxy-Authorization"));
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
            .unwrap();
    });
    let proxy = EgressRecorder::start(&log).unwrap();
    let mut client = TcpStream::connect(proxy.address()).unwrap();
    client
        .set_read_timeout(Some(Duration::from_secs(20)))
        .unwrap();
    write!(client, "POST http://{address}/v1?q=1 HTTP/1.1\r\nHost: {address}\r\nProxy-Authorization: secret\r\nContent-Length: 7\r\n\r\npayload").unwrap();
    let mut response = String::new();
    client.read_to_string(&mut response).unwrap();
    assert!(response.contains("200 OK"));
    assert!(response.ends_with("ok"));
    server.join().unwrap();
    let mut client = TcpStream::connect(proxy.address()).unwrap();
    client
        .set_read_timeout(Some(Duration::from_secs(20)))
        .unwrap();
    client
        .write_all(b"GET http://192.0.2.1/private HTTP/1.1\r\nHost: 192.0.2.1\r\n\r\n")
        .unwrap();
    let mut denied = String::new();
    client.read_to_string(&mut denied).unwrap();
    assert!(denied.starts_with("HTTP/1.1 403"));
    let records: Vec<Value> = fs::read_to_string(log)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(records.len(), 2);
    assert_eq!(records[0]["allowed"], true);
    assert_eq!(records[1]["allowed"], false);
}
