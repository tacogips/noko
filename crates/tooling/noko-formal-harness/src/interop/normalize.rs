//! Deterministic normalization of volatile capture metadata.
use serde_json::{Map, Value};

/// Values supplied by the capture environment, never read from process environment.
#[derive(Debug, Default)]
pub struct NormalizeConfig<'a> {
    pub temporary_paths: &'a [&'a str],
    pub hostnames: &'a [&'a str],
}

fn volatile_token(token: &str) -> Option<&'static str> {
    let bytes = token.as_bytes();
    let uuid = bytes.len() == 36
        && bytes.iter().enumerate().all(|(i, b)| {
            if [8, 13, 18, 23].contains(&i) {
                *b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        });
    if uuid {
        return Some("<UUID>");
    }
    let ulid = bytes.len() == 26
        && bytes[0] <= b'7'
        && bytes
            .iter()
            .all(|b| b.is_ascii_digit() || b"ABCDEFGHJKMNPQRSTVWXYZ".contains(b));
    if ulid {
        return Some("<ULID>");
    }
    // RFC 3339 timestamps have a date prefix and time separator. Parsing the
    // whole token avoids replacing ordinary version numbers or dates.
    if token.contains('T') && chrono::DateTime::parse_from_rfc3339(token).is_ok() {
        return Some("<TIMESTAMP>");
    }
    None
}

fn normalize_string(value: &str, config: &NormalizeConfig<'_>) -> String {
    let mut text = value.to_owned();
    // Capture directories are created by mktemp with this fixed prefix and an
    // eight-character suffix. Detect them without access to the original HOME
    // or TMPDIR, including the doubled separators emitted by some platforms.
    let marker = "noko-interop.";
    let mut search = 0;
    while let Some(offset) = text[search..].find(marker) {
        let at = search + offset;
        let end = at + marker.len() + 8;
        let valid = at > 0
            && text.as_bytes()[at - 1] == b'/'
            && text
                .as_bytes()
                .get(at + marker.len()..end)
                .is_some_and(|suffix| suffix.iter().all(u8::is_ascii_alphanumeric))
            && text
                .as_bytes()
                .get(end)
                .is_none_or(|b| !b.is_ascii_alphanumeric());
        if valid {
            let prefix = &text[..at];
            let start = prefix
                .rfind(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | '=' | '(' | ')'))
                .map_or(0, |index| index + 1);
            if text[start..at].starts_with('/') {
                text.replace_range(start..end, "<TEMP>");
                search = start + "<TEMP>".len();
                continue;
            }
        }
        search = at + marker.len();
    }
    for path in config.temporary_paths.iter().filter(|s| !s.is_empty()) {
        text = text.replace(path, "<TEMP>");
    }
    for hostname in config.hostnames.iter().filter(|s| !s.is_empty()) {
        text = text.replace(hostname, "<HOST>");
    }
    let mut result = String::new();
    let mut token = String::new();
    let flush = |result: &mut String, token: &mut String| {
        result.push_str(volatile_token(token).unwrap_or(token));
        token.clear();
    };
    for c in text.chars() {
        if c.is_ascii_alphanumeric() || matches!(c, '-' | ':' | '.' | '+' | '_') {
            token.push(c);
        } else {
            flush(&mut result, &mut token);
            result.push(c);
        }
    }
    flush(&mut result, &mut token);
    result
}

/// Recursively replace volatile values and put object keys in sorted order.
#[must_use]
pub fn normalize(value: &Value, config: &NormalizeConfig<'_>) -> Value {
    match value {
        Value::String(s) => Value::String(normalize_string(s, config)),
        Value::Array(items) => Value::Array(items.iter().map(|v| normalize(v, config)).collect()),
        Value::Object(items) => {
            let sorted: std::collections::BTreeMap<_, _> = items
                .iter()
                .map(|(k, v)| (k.clone(), normalize(v, config)))
                .collect();
            Value::Object(sorted.into_iter().collect::<Map<_, _>>())
        }
        other => other.clone(),
    }
}
