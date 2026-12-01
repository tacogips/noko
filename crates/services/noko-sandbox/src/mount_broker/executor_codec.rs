use super::{FullContainerId, LIMIT, invalid};
use std::io;

pub(super) const PODMAN_INFO_PATH: &str = "/v4.0.0/libpod/info";
pub(super) const PODMAN_MOUNTED_PATH: &str = "/v4.0.0/libpod/containers/showmounted";
pub(super) const PODMAN_IMAGE_PREFIX: &str = "/v4.0.0/libpod/images/";
pub(super) const PODMAN_CONTAINER_PREFIX: &str = "/v4.0.0/libpod/containers/";
const COMPAT_CONTAINER_PREFIX: &str = "/v1.41/containers/";

pub(super) fn parse_response(
    bytes: Vec<u8>,
    method: &str,
    path: &str,
) -> io::Result<(u16, Vec<u8>)> {
    if bytes.len() as u64 > LIMIT {
        return Err(invalid());
    }
    let split = bytes
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(invalid)?;
    let header = std::str::from_utf8(&bytes[..split]).map_err(|_| invalid())?;
    let mut lines = header.split("\r\n");
    let status = lines
        .next()
        .and_then(|s| s.strip_prefix("HTTP/1.1 "))
        .and_then(|s| s.split_whitespace().next())
        .and_then(|s| s.parse().ok())
        .ok_or_else(invalid)?;
    if !(200..=599).contains(&status) {
        return Err(invalid());
    }
    let exact_id = |prefix: &str, suffix: &str| {
        path.strip_prefix(prefix)
            .and_then(|value| value.strip_suffix(suffix))
            .is_some_and(|id| FullContainerId::new(id).is_ok())
    };
    let lost_create_inspect = path
        .strip_prefix("/v1.41/containers/noko-d22-")
        .and_then(|value| value.strip_suffix("/json"))
        .is_some_and(|nonce| {
            nonce.len() == 32
                && nonce
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        });
    let inspect = exact_id(COMPAT_CONTAINER_PREFIX, "/json")
        || exact_id(PODMAN_CONTAINER_PREFIX, "/json")
        || lost_create_inspect;
    let delete = method == "DELETE" && exact_id(COMPAT_CONTAINER_PREFIX, "?force=1");
    let start = method == "POST" && exact_id(COMPAT_CONTAINER_PREFIX, "/start");
    let init = method == "POST" && exact_id(PODMAN_CONTAINER_PREFIX, "/init");
    let native_inventory = matches!(path, PODMAN_INFO_PATH | PODMAN_MOUNTED_PATH)
        || exact_id(PODMAN_IMAGE_PREFIX, "/json");
    let allow_chunked = method == "GET"
        && ((status == 200 && (inspect || native_inventory))
            || path.ends_with("/logs?stdout=1&stderr=1"));
    let mut length = None;
    let mut chunked = false;
    for line in lines {
        let (name, value) = line.split_once(':').ok_or_else(invalid)?;
        if name.eq_ignore_ascii_case("upgrade")
            || (name.eq_ignore_ascii_case("connection")
                && value
                    .split(',')
                    .any(|v| v.trim().eq_ignore_ascii_case("upgrade")))
        {
            return Err(invalid());
        }
        if name.eq_ignore_ascii_case("transfer-encoding") {
            if !allow_chunked || chunked || !value.trim().eq_ignore_ascii_case("chunked") {
                return Err(invalid());
            }
            chunked = true;
        }
        if name.eq_ignore_ascii_case("content-length")
            && length
                .replace(value.trim().parse::<usize>().map_err(|_| invalid())?)
                .is_some()
        {
            return Err(invalid());
        }
    }
    let body = bytes[split + 4..].to_vec();
    if status == 204 {
        return if !chunked
            && body.is_empty()
            && (length == Some(0) || ((delete || start || init) && length.is_none()))
        {
            Ok((status, body))
        } else {
            Err(invalid())
        };
    }
    if chunked {
        if length.is_some() {
            return Err(invalid());
        }
        return Ok((status, decode_chunks(&body)?));
    }
    if length != Some(body.len()) {
        return Err(invalid());
    }
    Ok((status, body))
}

// Docker log and inspect responses may use HTTP chunk framing. Reject extensions and
// trailers so that only a single, unambiguous bounded message is accepted.
fn decode_chunks(mut input: &[u8]) -> io::Result<Vec<u8>> {
    let mut output = Vec::new();
    loop {
        let end = input
            .windows(2)
            .position(|w| w == b"\r\n")
            .ok_or_else(invalid)?;
        let size = std::str::from_utf8(&input[..end]).map_err(|_| invalid())?;
        if size.is_empty() || size.len() > 8 || !size.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(invalid());
        }
        let size = usize::from_str_radix(size, 16).map_err(|_| invalid())?;
        input = &input[end + 2..];
        if size == 0 {
            return if input == b"\r\n" {
                Ok(output)
            } else {
                Err(invalid())
            };
        }
        if size > input.len().saturating_sub(2)
            || output.len().saturating_add(size) > LIMIT as usize
            || input.get(size..size + 2) != Some(&b"\r\n"[..])
        {
            return Err(invalid());
        }
        output.extend_from_slice(&input[..size]);
        input = &input[size + 2..];
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_only_bounded_unambiguous_log_chunks() {
        let valid = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n";
        assert_eq!(
            parse_response(valid.to_vec(), "GET", "/logs?stdout=1&stderr=1")
                .unwrap()
                .1,
            b"ok"
        );
        for body in [
            &b"2\r\no\r\n0\r\n\r\n"[..],
            &b"2;x=1\r\nok\r\n0\r\n\r\n"[..],
            &b"0\r\nx: y\r\n\r\n"[..],
            &b"0\r\n\r\nextra"[..],
        ] {
            let mut response = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".to_vec();
            response.extend_from_slice(body);
            assert!(parse_response(response, "GET", "/logs?stdout=1&stderr=1").is_err());
        }
        let mut oversized = format!("{:x}\r\n", LIMIT + 1).into_bytes();
        oversized.extend(vec![b'x'; LIMIT as usize + 1]);
        oversized.extend_from_slice(b"\r\n0\r\n\r\n");
        assert!(decode_chunks(&oversized).is_err());
        assert!(decode_chunks(b"fffffffff\r\n").is_err());
        assert!(parse_response(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n0\r\n\r\n".to_vec(), "GET", "/logs?stdout=1&stderr=1").is_err());
    }

    #[test]
    fn rejects_ambiguous_or_truncated_responses() {
        assert!(
            parse_response(
                b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}".to_vec(),
                "GET",
                "/version"
            )
            .is_ok()
        );
        for reply in [
            &b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n{}"[..],
            &b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}"[..],
            &b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"[..],
        ] {
            assert!(parse_response(reply.to_vec(), "GET", "/version").is_err());
        }
    }
    #[test]
    fn lost_create_name_inspection_has_exact_chunked_scope() {
        let nonce = "b".repeat(32);
        let path = format!("/v1.41/containers/noko-d22-{nonce}/json");
        let reply = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n";
        assert_eq!(
            parse_response(reply.to_vec(), "GET", &path).unwrap(),
            (200, b"{}".to_vec())
        );
        for wrong in [
            format!("{path}?extra=1"),
            "/v1.41/containers/noko-d22-ab/json".to_owned(),
            format!("/v1.41/containers/external-{nonce}/json"),
        ] {
            assert!(parse_response(reply.to_vec(), "GET", &wrong).is_err());
        }
        assert!(parse_response(reply.to_vec(), "POST", &path).is_err());
    }

    #[test]
    fn exact_native_podman_read_and_init_framing_is_scoped() {
        let id = "a".repeat(64);
        let inspect = format!("{PODMAN_CONTAINER_PREFIX}{id}/json");
        let init = format!("{PODMAN_CONTAINER_PREFIX}{id}/init");
        let short_init = format!("{PODMAN_CONTAINER_PREFIX}abc/init");
        let query_init = format!("{init}?retry=1");
        let chunked = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n";
        let no_content = b"HTTP/1.1 204 No Content\r\n\r\n";
        let image = format!("{PODMAN_IMAGE_PREFIX}{id}/json");
        for path in [
            PODMAN_INFO_PATH,
            PODMAN_MOUNTED_PATH,
            inspect.as_str(),
            image.as_str(),
        ] {
            assert_eq!(
                parse_response(chunked.to_vec(), "GET", path).unwrap(),
                (200, b"{}".to_vec())
            );
            assert!(parse_response(chunked.to_vec(), "POST", path).is_err());
        }
        assert_eq!(
            parse_response(no_content.to_vec(), "POST", &init).unwrap(),
            (204, vec![])
        );
        for (method, path) in [
            ("GET", init.as_str()),
            ("POST", short_init.as_str()),
            ("POST", query_init.as_str()),
            ("POST", PODMAN_INFO_PATH),
        ] {
            assert!(parse_response(no_content.to_vec(), method, path).is_err());
        }
        assert!(parse_response(chunked.to_vec(), "POST", &init).is_err());
        for path in [
            "/v4.0.0/libpod/images/tag:latest/json",
            "/v4.0.0/libpod/containers/showmounted?all=1",
        ] {
            assert!(parse_response(chunked.to_vec(), "GET", path).is_err());
        }
    }

    #[test]
    fn exact_inspect_delete_and_start_framing_is_scoped() {
        let id = "a".repeat(64);
        let inspect = format!("/v1.41/containers/{id}/json");
        let delete = format!("/v1.41/containers/{id}?force=1");
        let start = format!("/v1.41/containers/{id}/start");
        let chunked = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n";
        assert_eq!(
            parse_response(chunked.to_vec(), "GET", &inspect).unwrap(),
            (200, b"{}".to_vec())
        );
        for (method, path) in [
            ("POST", inspect.as_str()),
            ("GET", "/v1.41/containers/abc/json"),
            ("GET", "/version"),
        ] {
            assert!(parse_response(chunked.to_vec(), method, path).is_err());
        }
        let framed_no_content = b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n";
        assert!(parse_response(framed_no_content.to_vec(), "POST", "/start").is_ok());
        let no_content = b"HTTP/1.1 204 No Content\r\n\r\n";
        assert_eq!(
            parse_response(no_content.to_vec(), "DELETE", &delete).unwrap(),
            (204, vec![])
        );
        assert_eq!(
            parse_response(no_content.to_vec(), "POST", &start).unwrap(),
            (204, vec![])
        );
        for (method, path) in [
            ("GET", delete.as_str()),
            ("DELETE", "/v1.41/containers/abc?force=1"),
            ("DELETE", "/version"),
            ("GET", start.as_str()),
            ("POST", "/v1.41/containers/abc/start"),
            ("POST", "/v1.41/containers/abc/start?extra=1"),
            ("POST", "/start"),
        ] {
            assert!(parse_response(no_content.to_vec(), method, path).is_err());
        }
        for reply in [
            &b"HTTP/1.1 204 No Content\r\n\r\nx"[..],
            &b"HTTP/1.1 204 No Content\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"[..],
            &b"HTTP/1.1 200 OK\r\n\r\n"[..],
            &b"HTTP/1.1 101 Switching Protocols\r\nContent-Length: 0\r\n\r\n"[..],
            &b"HTTP/1.1 200 OK\r\nUpgrade: tcp\r\nContent-Length: 0\r\n\r\n"[..],
            &b"HTTP/1.1 200 OK\r\nConnection: close, Upgrade\r\nContent-Length: 0\r\n\r\n"[..],
            &b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n0\r\n\r\n"
                [..],
            &b"HTTP/1.1 404 Not Found\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"[..],
        ] {
            assert!(parse_response(reply.to_vec(), "GET", &inspect).is_err());
        }
        for reply in [
            &b"HTTP/1.1 204 No Content\r\n\r\nx"[..],
            &b"HTTP/1.1 204 No Content\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"[..],
        ] {
            assert!(parse_response(reply.to_vec(), "POST", &start).is_err());
        }
    }
}
