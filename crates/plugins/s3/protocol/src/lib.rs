#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use noko_plugin_s3_core::{BucketName, ObjectKey, Operation};

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
#[error("invalid S3 protocol request")]
pub struct ProtocolError;

#[derive(Debug, PartialEq, Eq)]
pub struct Target {
    pub bucket: Option<BucketName>,
    pub key: Option<ObjectKey>,
}

/// Resolves a path-style request or a host matching one of the configured suffixes.
pub fn resolve_target(
    host: &str,
    path: &str,
    virtual_host_suffixes: &[String],
) -> Result<Target, ProtocolError> {
    let host = host
        .split(':')
        .next()
        .ok_or(ProtocolError)?
        .trim_end_matches('.');
    let path = path.strip_prefix('/').ok_or(ProtocolError)?;
    let virtual_bucket = virtual_host_suffixes.iter().find_map(|suffix| {
        let prefix = host.strip_suffix(suffix.as_str())?.strip_suffix('.')?;
        (!prefix.is_empty()).then_some(prefix)
    });
    let (bucket, key) = if let Some(bucket) = virtual_bucket {
        (Some(bucket), path)
    } else if path.is_empty() {
        (None, "")
    } else {
        let (bucket, key) = path.split_once('/').unwrap_or((path, ""));
        (Some(bucket), key)
    };
    let bucket = bucket
        .map(|s| BucketName::parse(s).map_err(|_| ProtocolError))
        .transpose()?;
    let key = if key.is_empty() {
        None
    } else {
        Some(ObjectKey::parse(&percent_decode(key)?).map_err(|_| ProtocolError)?)
    };
    Ok(Target { bucket, key })
}

fn percent_decode(value: &str) -> Result<String, ProtocolError> {
    let bytes = value.as_bytes();
    let mut output = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = bytes.get(i + 1..i + 3).ok_or(ProtocolError)?;
            let text = std::str::from_utf8(hex).map_err(|_| ProtocolError)?;
            output.push(u8::from_str_radix(text, 16).map_err(|_| ProtocolError)?);
            i += 3;
        } else {
            output.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(output).map_err(|_| ProtocolError)
}

pub fn route_request(
    method: &str,
    target: &Target,
    list_type_v2: bool,
) -> Result<Operation, ProtocolError> {
    match (
        method,
        target.bucket.is_some(),
        target.key.is_some(),
        list_type_v2,
    ) {
        ("GET", false, false, _) => Ok(Operation::ListBuckets),
        ("HEAD", true, false, _) => Ok(Operation::HeadBucket),
        ("GET", true, false, true) => Ok(Operation::ListObjectsV2),
        ("HEAD", true, true, _) => Ok(Operation::HeadObject),
        ("GET", true, true, _) => Ok(Operation::GetObject),
        ("PUT", true, true, _) => Ok(Operation::PutObject),
        ("DELETE", true, true, _) => Ok(Operation::DeleteObject),
        _ => Err(ProtocolError),
    }
}

pub fn escape_xml(value: &str) -> String {
    let mut out = String::new();
    for c in value.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(c),
        }
    }
    out
}

pub fn encode_error(code: &str, message: &str) -> String {
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>{}</Code><Message>{}</Message></Error>",
        escape_xml(code),
        escape_xml(message)
    )
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ListObjectsV2 {
    pub keys: Vec<String>,
    pub common_prefixes: Vec<String>,
    pub next_continuation_token: Option<String>,
    pub is_truncated: bool,
}

pub fn encode_list_objects_v2(list: &ListObjectsV2) -> String {
    let mut xml = String::from("<?xml version=\"1.0\" encoding=\"UTF-8\"?><ListBucketResult>");
    for key in &list.keys {
        xml.push_str(&format!(
            "<Contents><Key>{}</Key></Contents>",
            escape_xml(key)
        ));
    }
    for prefix in &list.common_prefixes {
        xml.push_str(&format!(
            "<CommonPrefixes><Prefix>{}</Prefix></CommonPrefixes>",
            escape_xml(prefix)
        ));
    }
    xml.push_str(if list.is_truncated {
        "<IsTruncated>true</IsTruncated>"
    } else {
        "<IsTruncated>false</IsTruncated>"
    });
    if let Some(token) = &list.next_continuation_token {
        xml.push_str(&format!(
            "<NextContinuationToken>{}</NextContinuationToken>",
            escape_xml(token)
        ));
    }
    xml.push_str("</ListBucketResult>");
    xml
}

/// Parses a bounded, DTD-free ListObjectsV2 response.
pub fn parse_list_objects_v2_xml(
    input: &[u8],
    max_xml_bytes: usize,
) -> Result<ListObjectsV2, ProtocolError> {
    if input.len() > max_xml_bytes {
        return Err(ProtocolError);
    }
    let xml = std::str::from_utf8(input).map_err(|_| ProtocolError)?;
    if xml.contains("<!") {
        return Err(ProtocolError);
    }
    let mut stack: Vec<String> = Vec::new();
    let mut result = ListObjectsV2::default();
    let mut rest = xml;
    let mut root_seen = false;
    let mut root_closed = false;
    while !rest.is_empty() {
        let Some(pos) = rest.find('<') else {
            if rest.trim().is_empty() {
                break;
            }
            return Err(ProtocolError);
        };
        let text = &rest[..pos];
        if !text.is_empty() {
            let value = unescape_xml(text)?;
            match stack
                .iter()
                .map(String::as_str)
                .collect::<Vec<_>>()
                .as_slice()
            {
                ["ListBucketResult", "Contents", "Key"] => result.keys.push(value),
                ["ListBucketResult", "CommonPrefixes", "Prefix"] => {
                    result.common_prefixes.push(value)
                }
                ["ListBucketResult", "NextContinuationToken"] => {
                    result.next_continuation_token = Some(value)
                }
                ["ListBucketResult", "IsTruncated"] => {
                    result.is_truncated = match value.as_str() {
                        "true" => true,
                        "false" => false,
                        _ => return Err(ProtocolError),
                    }
                }
                [] if !text.trim().is_empty() => return Err(ProtocolError),
                _ => {}
            }
        }
        rest = &rest[pos + 1..];
        let end = rest.find('>').ok_or(ProtocolError)?;
        let tag = &rest[..end];
        rest = &rest[end + 1..];
        if tag.starts_with('?') && tag.ends_with('?') && !root_seen {
            continue;
        }
        if let Some(close) = tag.strip_prefix('/') {
            if stack.pop().as_deref() != Some(close.trim()) {
                return Err(ProtocolError);
            }
            if stack.is_empty() {
                root_closed = true;
            }
        } else {
            if root_closed {
                return Err(ProtocolError);
            }
            let self_closing = tag.ends_with('/');
            let name = tag
                .trim_end_matches('/')
                .split_ascii_whitespace()
                .next()
                .ok_or(ProtocolError)?;
            if name.is_empty()
                || !name
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-' | b':' | b'.'))
            {
                return Err(ProtocolError);
            }
            if stack.is_empty() {
                if root_seen || name != "ListBucketResult" {
                    return Err(ProtocolError);
                }
                root_seen = true;
            }
            if !self_closing {
                stack.push(name.to_owned());
            } else if stack.is_empty() {
                root_closed = true;
            }
        }
    }
    if !root_closed || !stack.is_empty() {
        return Err(ProtocolError);
    }
    Ok(result)
}

fn unescape_xml(text: &str) -> Result<String, ProtocolError> {
    let mut out = String::new();
    let mut rest = text;
    while let Some(index) = rest.find('&') {
        out.push_str(&rest[..index]);
        rest = &rest[index + 1..];
        let end = rest.find(';').ok_or(ProtocolError)?;
        let entity = &rest[..end];
        let character = match entity {
            "amp" => '&',
            "lt" => '<',
            "gt" => '>',
            "quot" => '"',
            "apos" => '\'',
            _ => {
                let number = entity.strip_prefix('#').ok_or(ProtocolError)?;
                let (number, radix) = number.strip_prefix('x').map_or((number, 10), |n| (n, 16));
                char::from_u32(u32::from_str_radix(number, radix).map_err(|_| ProtocolError)?)
                    .ok_or(ProtocolError)?
            }
        };
        out.push(character);
        rest = &rest[end + 1..];
    }
    out.push_str(rest);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    #[test]
    fn resolves_and_routes_addressing() {
        let suffixes = vec!["s3.example.test".to_owned()];
        let path = resolve_target("s3.example.test", "/bucket/a%20b", &suffixes).unwrap();
        assert_eq!(path.bucket.as_ref().unwrap().as_str(), "bucket");
        assert_eq!(path.key.as_ref().unwrap().as_str(), "a b");
        assert_eq!(
            route_request("GET", &path, false).unwrap(),
            Operation::GetObject
        );
        let host = resolve_target("bucket.s3.example.test", "/", &suffixes).unwrap();
        assert_eq!(
            route_request("GET", &host, true).unwrap(),
            Operation::ListObjectsV2
        );
        assert!(resolve_target("s3.example.test", "/bucket/%2e%2e/a", &suffixes).is_err());
    }
    #[test]
    fn rejects_xxe_and_size() {
        for xml in [
            "<!DOCTYPE x><ListBucketResult/>",
            "<!ENTITY x 'x'><ListBucketResult/>",
        ] {
            assert!(parse_list_objects_v2_xml(xml.as_bytes(), 1000).is_err());
        }
        assert!(parse_list_objects_v2_xml(b"<ListBucketResult/>", 2).is_err());
    }
    #[test]
    fn preserves_whitespace_only_keys_and_prefixes() {
        let list = ListObjectsV2 {
            keys: vec![" ".into(), "\t\n".into()],
            common_prefixes: vec!["  ".into()],
            ..Default::default()
        };
        let xml = encode_list_objects_v2(&list);
        assert_eq!(
            parse_list_objects_v2_xml(xml.as_bytes(), 1000).unwrap(),
            list
        );
    }
    #[test]
    fn escapes_and_parses_keys() {
        let list = ListObjectsV2 {
            keys: vec!["a&<>\"'b".into()],
            ..Default::default()
        };
        let xml = encode_list_objects_v2(&list);
        assert!(xml.contains("a&amp;&lt;&gt;&quot;&apos;b"));
        assert_eq!(
            parse_list_objects_v2_xml(xml.as_bytes(), 1000).unwrap(),
            list
        );
    }
    proptest! {
        #[test]
        fn roundtrips_xml_characters(key in "[a-zA-Z0-9&<>\"']{1,64}") {
            let list = ListObjectsV2 { keys: vec![key], ..Default::default() };
            let xml = encode_list_objects_v2(&list);
            prop_assert_eq!(parse_list_objects_v2_xml(xml.as_bytes(), 10000).unwrap(), list);
        }
    }
}
