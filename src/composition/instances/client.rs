//! Authenticated local operator control client.
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Read, Write},
    os::unix::net::UnixStream,
    path::Path,
};

pub(crate) fn request(app_root: &Path, op: &str, args: &Value) -> Result<Value, String> {
    let socket = app_root.join("control.sock");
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
