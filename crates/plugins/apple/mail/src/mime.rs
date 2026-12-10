use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use std::collections::BTreeMap;

/// A MIME entity with decoded body and nested parts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MimePart {
    pub headers: BTreeMap<String, String>,
    pub body: Vec<u8>,
    pub text: String,
    pub charset_fallback: bool,
    pub parts: Vec<MimePart>,
}
fn invalid(message: &str) -> AppleError {
    AppleError::coded(ErrorCode::InvalidArgument, message)
}
/// Extract the message from an emlx byte stream using its bounded length prefix.
pub fn parse_emlx(data: &[u8], max_bytes: usize) -> Result<&[u8], AppleError> {
    let newline = data
        .iter()
        .position(|b| *b == b'\n')
        .ok_or_else(|| invalid("Missing message length"))?;
    let size: usize = std::str::from_utf8(&data[..newline])
        .ok()
        .and_then(|s| s.trim().parse().ok())
        .ok_or_else(|| invalid("Invalid message length"))?;
    if size > max_bytes {
        return Err(AppleError::coded(
            ErrorCode::FileTooLarge,
            "Message exceeds the configured limit",
        ));
    }
    let start = newline + 1;
    let end = start
        .checked_add(size)
        .ok_or_else(|| invalid("Invalid message length"))?;
    data.get(start..end)
        .ok_or_else(|| invalid("Truncated message"))
}
fn qp(input: &[u8], header: bool) -> Vec<u8> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < input.len() {
        if header && input[i] == b'_' {
            out.push(b' ');
            i += 1;
        } else if input[i] == b'=' && input.get(i + 1) == Some(&b'\n') {
            i += 2;
        } else if input[i] == b'=' && input.get(i + 1..i + 3) == Some(b"\r\n") {
            i += 3;
        } else if input[i] == b'=' && i + 2 < input.len() {
            let digits = &input[i + 1..i + 3];
            if let Ok(text) = std::str::from_utf8(digits)
                && let Ok(value) = u8::from_str_radix(text, 16)
            {
                out.push(value);
                i += 3;
            } else {
                out.push(input[i]);
                i += 1;
            }
        } else {
            out.push(input[i]);
            i += 1;
        }
    }
    out
}
fn charset(bytes: &[u8], name: &str) -> (String, bool) {
    match name.to_ascii_lowercase().as_str() {
        "iso-8859-1" | "latin1" => (bytes.iter().map(|b| char::from(*b)).collect(), false),
        "" | "utf-8" | "us-ascii" => (String::from_utf8_lossy(bytes).into_owned(), false),
        _ => (String::from_utf8_lossy(bytes).into_owned(), true),
    }
}
fn decode_word(value: &str) -> (String, bool) {
    let mut result = String::new();
    let mut fallback = false;
    let mut rest = value;
    let mut previous_encoded = false;
    while let Some(start) = rest.find("=?") {
        let prefix = &rest[..start];
        let encoded = &rest[start + 2..];
        let Some((cs, remainder)) = encoded.split_once('?') else {
            result.push_str(rest);
            return (result, fallback);
        };
        let Some((enc, payload)) = remainder.split_once('?') else {
            result.push_str(rest);
            return (result, fallback);
        };
        let Some(end) = payload.find("?=") else {
            result.push_str(rest);
            return (result, fallback);
        };
        let data = &payload[..end];
        let word_len = cs.len() + enc.len() + data.len() + 6;
        {
            let bytes = if enc.eq_ignore_ascii_case("b") {
                STANDARD.decode(data).ok()
            } else if enc.eq_ignore_ascii_case("q") {
                Some(qp(data.as_bytes(), true))
            } else {
                None
            };
            if !(previous_encoded && bytes.is_some() && prefix.chars().all(char::is_whitespace)) {
                result.push_str(prefix);
            }
            previous_encoded = bytes.is_some();
            if let Some(bytes) = bytes {
                let (decoded, unknown) = charset(&bytes, cs);
                fallback |= unknown;
                result.push_str(&decoded);
            } else {
                result.push_str(&rest[start..start + word_len]);
            }
        }
        rest = &payload[end + 2..];
    }
    result.push_str(rest);
    (result, fallback)
}
fn parameter<'a>(content: &'a str, name: &str) -> Option<&'a str> {
    content
        .split(';')
        .skip(1)
        .filter_map(|p| p.trim().split_once('='))
        .find(|(k, _)| k.trim().eq_ignore_ascii_case(name))
        .map(|(_, v)| v.trim().trim_matches('"'))
}
/// Parse MIME headers, transfer encodings and multipart children tolerantly.
pub fn parse_mime(data: &[u8]) -> Result<MimePart, AppleError> {
    parse_part(data, 0)
}
fn parse_part(data: &[u8], depth: usize) -> Result<MimePart, AppleError> {
    if depth > 32 {
        return Err(invalid("MIME nesting exceeds the limit"));
    }
    let split = data
        .windows(4)
        .position(|x| x == b"\r\n\r\n")
        .map(|n| (n, 4))
        .into_iter()
        .chain(data.windows(2).position(|x| x == b"\n\n").map(|n| (n, 2)))
        .min_by_key(|(n, _)| *n)
        .unwrap_or((data.len(), 0));
    let header_text = String::from_utf8_lossy(&data[..split.0]);
    let mut unfolded: Vec<String> = Vec::new();
    for line in header_text.lines() {
        let line = line.trim_end_matches('\r');
        if line.starts_with([' ', '\t']) {
            if let Some(last) = unfolded.last_mut() {
                last.push(' ');
                last.push_str(line.trim());
            }
        } else {
            unfolded.push(line.to_string());
        }
    }
    let mut headers = BTreeMap::new();
    let mut header_charset_fallback = false;
    for line in unfolded {
        if let Some((key, value)) = line.split_once(':') {
            let (decoded, fallback) = decode_word(value.trim());
            header_charset_fallback |= fallback;
            headers.insert(key.trim().to_ascii_lowercase(), decoded);
        }
    }
    let content = headers
        .get("content-type")
        .map_or("text/plain", String::as_str);
    let raw = &data[split.0 + split.1..];
    let transfer = headers
        .get("content-transfer-encoding")
        .map_or("", String::as_str);
    let body = if transfer.eq_ignore_ascii_case("base64") {
        STANDARD
            .decode(
                raw.iter()
                    .copied()
                    .filter(|b| !b.is_ascii_whitespace())
                    .collect::<Vec<_>>(),
            )
            .unwrap_or_else(|_| raw.to_vec())
    } else if transfer.eq_ignore_ascii_case("quoted-printable") {
        qp(raw, false)
    } else {
        raw.to_vec()
    };
    let (text, charset_fallback) = charset(&body, parameter(content, "charset").unwrap_or(""));
    let mut parts = Vec::new();
    if content.to_ascii_lowercase().starts_with("multipart/")
        && let Some(boundary) = parameter(content, "boundary")
    {
        let marker = format!("--{boundary}");
        let mut start = None;
        let mut pos = 0;
        for line in raw.split_inclusive(|b| *b == b'\n') {
            let trimmed = line.strip_suffix(b"\n").unwrap_or(line);
            let trimmed = trimmed.strip_suffix(b"\r").unwrap_or(trimmed);
            if trimmed == marker.as_bytes() || trimmed == format!("{marker}--").as_bytes() {
                if let Some(begin) = start {
                    let mut end = pos;
                    if end > begin && raw[end - 1] == b'\n' {
                        end -= 1;
                        if end > begin && raw[end - 1] == b'\r' {
                            end -= 1;
                        }
                    }
                    parts.push(parse_part(&raw[begin..end], depth + 1)?);
                }
                if trimmed.ends_with(b"--") {
                    break;
                }
                start = Some(pos + line.len());
            }
            pos += line.len();
        }
    }
    Ok(MimePart {
        headers,
        body,
        text,
        charset_fallback: charset_fallback || header_charset_fallback,
        parts,
    })
}

#[cfg(test)]
mod divergence_tests {
    use super::*;
    #[test]
    fn first_header_separator_wins() {
        let part = parse_mime(b"Subject: x\n\nbody\r\n\r\nrest").unwrap();
        assert_eq!(part.body, b"body\r\n\r\nrest");
    }
    #[test]
    fn adjacent_encoded_words_drop_whitespace() {
        assert_eq!(
            decode_word("=?UTF-8?Q?hello?=  =?UTF-8?Q?world?=").0,
            "helloworld"
        );
    }
    #[test]
    fn multipart_removes_only_boundary_line_break() {
        let part = parse_mime(b"Content-Type: multipart/mixed; boundary=x\r\n\r\n--x\r\nContent-Type: text/plain\r\n\r\nhello\r\n\r\n--x--\r\n").unwrap();
        assert_eq!(part.parts[0].body, b"hello\r\n");
    }
}
