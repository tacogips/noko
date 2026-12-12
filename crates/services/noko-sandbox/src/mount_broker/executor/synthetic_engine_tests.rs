use super::*;
use crate::mount_broker::EngineGeneration;
use std::{
    os::unix::{fs::PermissionsExt, net::UnixListener},
    thread,
};

#[test]
fn podman_preflight_requires_bound_storage_before_connecting() {
    let config = HostEngineConfig::new(
        "/not-present/engine.sock".into(),
        0,
        0,
        EngineGeneration::new("fixture").unwrap(),
    )
    .unwrap();
    let engine = DockerEngine {
        config: &config,
        profile: EngineProfile::PodmanCompat,
        control: EngineIoControl::new(Instant::now() + Duration::from_secs(10)),
    };
    assert_eq!(
        engine.preflight_podman().unwrap_err().kind(),
        io::ErrorKind::PermissionDenied
    );
}

#[test]
fn attach_exact_input_eof_and_bad_handshakes() {
    let dir = tempfile::Builder::new()
        .prefix("d22-stdin-")
        .tempdir_in(".")
        .unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = std::fs::canonicalize(dir.path())
        .unwrap()
        .join("engine.sock");
    let listener = UnixListener::bind(&path).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let server = thread::spawn(move || {
        for case in 0..4 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") {
                let mut byte = [0];
                stream.read_exact(&mut byte).unwrap();
                request.push(byte[0]);
            }
            let query = if case == 3 {
                "stdin=0&stdout=1&stderr=1"
            } else {
                "stdin=1&stdout=0&stderr=0"
            };
            assert!(String::from_utf8(request).unwrap().starts_with(&format!(
                "POST /v1.41/containers/{}/attach?stream=1&{} ",
                "a".repeat(64),
                query
            )));
            match case {
                0 => {
                    stream
                        .write_all(
                            b"HTTP/1.1 101 UPGRADED\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n",
                        )
                        .unwrap();
                    let mut input = Vec::new();
                    stream.read_to_end(&mut input).unwrap();
                    assert_eq!(input, b"hello\0world");
                }
                1 => {
                    stream
                        .write_all(
                            b"HTTP/1.1 101 UPGRADED\r\nConnection: close\r\nUpgrade: tcp\r\n\r\n",
                        )
                        .unwrap();
                }
                2 => {
                    let _ = stream.write_all(&vec![b'x'; 8193]);
                }
                _ => {
                    stream.write_all(b"HTTP/1.1 101 UPGRADED\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n\x01\x00\x00\x00\x00\x00\x00\x03abc").unwrap();
                }
            }
        }
    });
    let uid = rustix::process::getuid().as_raw();
    let config =
        HostEngineConfig::new(path, uid, uid, EngineGeneration::new("fixture").unwrap()).unwrap();
    let engine = DockerEngine {
        config: &config,
        profile: EngineProfile::Docker,
        control: EngineIoControl::new(Instant::now() + Duration::from_secs(10)),
    };
    let id = FullContainerId::new("a".repeat(64)).unwrap();
    let mut stream = engine.attach_stdin(&id).unwrap();
    stream.write_all(b"hello\0world").unwrap();
    stream.shutdown(std::net::Shutdown::Write).unwrap();
    drop(stream);
    assert!(engine.attach_stdin(&id).is_err());
    assert!(engine.attach_stdin(&id).is_err());
    let mut output =
        super::super::output::OutputStream::new(2, 2, 3, super::super::output::READ_CHUNK_BYTES);
    output.attach(engine.attach(&id, false).unwrap());
    assert_eq!(
        output.poll().unwrap(),
        super::super::OutputPoll::Progress {
            stderr: false,
            bytes: b"abc".to_vec()
        }
    );
    assert_eq!(output.poll().unwrap(), super::super::OutputPoll::Finished);
    assert_eq!(output.stdout(), b"ab");
    assert!(output.truncated());
    server.join().unwrap();
}

#[test]
fn authenticated_transport_sends_create_and_start_and_reports_lost_reply() {
    let dir = tempfile::Builder::new()
        .prefix("d22-engine-")
        .tempdir_in(".")
        .unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = std::fs::canonicalize(dir.path())
        .unwrap()
        .join("engine.sock");
    let listener = UnixListener::bind(&path).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let server = thread::spawn(move || {
        let mut requests = Vec::new();
        for response in [
            Some(
                r#"{"ApiVersion":"1.41","MinAPIVersion":"1.41","Components":[{"Name":"Engine"}]}"#,
            ),
            Some(r#"{"Id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#),
            Some(""),
            None,
        ] {
            let (mut stream, _) = listener.accept().unwrap();
            let mut bytes = Vec::new();
            let mut chunk = [0; 1024];
            loop {
                let n = stream.read(&mut chunk).unwrap();
                assert_ne!(n, 0);
                bytes.extend_from_slice(&chunk[..n]);
                if let Some(end) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
                    let headers = std::str::from_utf8(&bytes[..end]).unwrap();
                    let len: usize = headers
                        .lines()
                        .find_map(|l| l.strip_prefix("Content-Length: "))
                        .unwrap()
                        .parse()
                        .unwrap();
                    if bytes.len() >= end + 4 + len {
                        break;
                    }
                }
            }
            requests.push(String::from_utf8(bytes).unwrap());
            if let Some(body) = response {
                let status = if requests.len() == 2 {
                    "201 Created"
                } else if requests.len() == 3 {
                    "204 No Content"
                } else {
                    "200 OK"
                };
                write!(
                    stream,
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                )
                .unwrap();
            }
        }
        requests
    });
    let uid = rustix::process::getuid().as_raw();
    let config =
        HostEngineConfig::new(path, uid, uid, EngineGeneration::new("fixture").unwrap()).unwrap();
    let engine = DockerEngine::connect(&config).unwrap();
    assert_eq!(
        engine
            .request("POST", "/v1.41/containers/create", Some(b"{}"))
            .unwrap()
            .0,
        201
    );
    assert_eq!(
        engine
            .request(
                "POST",
                &format!("/v1.41/containers/{}/start", "a".repeat(64)),
                None
            )
            .unwrap()
            .0,
        204
    );
    assert!(
        engine
            .request("POST", "/v1.41/containers/create", Some(b"{}"))
            .is_err()
    );
    let requests = server.join().unwrap();
    assert!(requests[1].starts_with("POST /v1.41/containers/create "));
    assert!(requests[2].starts_with(&format!("POST /v1.41/containers/{}/start ", "a".repeat(64))));
}
