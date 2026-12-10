//! Authenticated local operator control client.
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Read, Write},
    os::unix::net::UnixStream,
    path::Path,
};

pub(crate) fn request(app_root: &Path, op: &str, args: &Value) -> Result<Value, String> {
    let socket = app_root.join("control.sock");
    request_inner(app_root, &socket, op, args, false)
}

pub(crate) fn request_at(
    app_root: &Path,
    socket: &Path,
    op: &str,
    args: &Value,
) -> Result<Value, String> {
    request_inner(app_root, socket, op, args, true)
}

fn request_inner(
    app_root: &Path,
    socket: &Path,
    op: &str,
    args: &Value,
    bounded: bool,
) -> Result<Value, String> {
    let mut stream = UnixStream::connect(socket).map_err(|error| {
        if matches!(
            error.kind(),
            std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
        ) {
            "app_not_running".to_owned()
        } else {
            error.to_string()
        }
    })?;
    if bounded {
        stream
            .set_read_timeout(Some(std::time::Duration::from_secs(5)))
            .map_err(|error| error.to_string())?;
        stream
            .set_write_timeout(Some(std::time::Duration::from_secs(5)))
            .map_err(|error| error.to_string())?;
    }
    let root = noko_fsafe::Root::open(app_root, true, None).map_err(|error| error.to_string())?;
    let token = root
        .read_file_checked(
            "operator.token",
            128,
            &noko_fsafe::OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
        )
        .map_err(|error| error.to_string())?;
    let token = std::str::from_utf8(&token).map_err(|_| "invalid operator token")?;
    if token.len() != 64 || !token.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err("invalid operator token".into());
    }
    serde_json::to_writer(
        &mut stream,
        &json!({"token": token, "op": op, "args": args}),
    )
    .map_err(|error| error.to_string())?;
    stream.write_all(b"\n").map_err(|error| error.to_string())?;
    let mut line = String::new();
    BufReader::new(stream)
        .take(65537)
        .read_line(&mut line)
        .map_err(|error| error.to_string())?;
    if line.len() > 65536 {
        return Err("control response too large".into());
    }
    let response: Value = serde_json::from_str(&line).map_err(|error| error.to_string())?;
    if response.get("ok").and_then(Value::as_bool) == Some(true) {
        Ok(response.get("result").cloned().unwrap_or(Value::Null))
    } else {
        Err(response
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("invalid control response")
            .to_owned())
    }
}

#[cfg(test)]
mod tui_tests {
    use super::*;
    use std::{
        os::unix::{fs::PermissionsExt, net::UnixListener},
        thread,
    };

    #[test]
    fn custom_socket_uses_checked_operator_token() {
        let root = tempfile::tempdir().unwrap();
        let root_path = root.path().canonicalize().unwrap();
        let token = "a".repeat(64);
        let token_path = root.path().join("operator.token");
        std::fs::write(&token_path, &token).unwrap();
        std::fs::set_permissions(&token_path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let socket = root.path().join("custom.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(request["token"], token);
            assert_eq!(request["op"], "tui.drones");
            stream.write_all(b"{\"ok\":true,\"result\":[]}\n").unwrap();
        });
        assert_eq!(
            request_at(&root_path, &socket, "tui.drones", &Value::Null).unwrap(),
            json!([])
        );
        server.join().unwrap();
    }
}
