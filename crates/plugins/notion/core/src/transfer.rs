//! Validation helpers for native file transfers.

/// Identify supported images by their leading bytes.
#[must_use]
pub fn image_content_type(data: &[u8]) -> Option<&'static str> {
    if data.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("image/png")
    } else if data.starts_with(b"\xff\xd8\xff") {
        Some("image/jpeg")
    } else if data.starts_with(b"GIF87a") || data.starts_with(b"GIF89a") {
        Some("image/gif")
    } else if data.len() >= 12 && &data[..4] == b"RIFF" && &data[8..12] == b"WEBP" {
        Some("image/webp")
    } else {
        None
    }
}

/// Accept only the provider-owned HTTPS file buckets and safe URL paths.
#[must_use]
pub fn trusted_file_url(raw: &str) -> bool {
    if !raw.starts_with("https://")
        || raw.contains('#')
        || !raw.is_ascii()
        || raw.bytes().any(|b| b <= b' ' || b == 127 || b == b'\\')
    {
        return false;
    }
    let Some(rest) = raw.strip_prefix("https://") else {
        return false;
    };
    let authority = rest.split(['/', '?']).next().unwrap_or("");
    if authority.contains('@') {
        return false;
    }
    let raw_path = rest
        .split_once('/')
        .map_or("", |(_, path)| path.split('?').next().unwrap_or(""));
    let lower = raw_path.to_ascii_lowercase();
    if lower.contains("%2f")
        || lower.contains("%5c")
        || lower.contains("%2e")
        || raw_path.contains("..")
    {
        return false;
    }
    let Ok(url) = url::Url::parse(raw) else {
        return false;
    };
    if url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port_or_known_default() != Some(443)
        || url.fragment().is_some()
    {
        return false;
    }
    matches!(
        url.host_str(),
        Some("prod-files-secure.s3.us-west-2.amazonaws.com")
    ) || (url.host_str() == Some("s3.us-west-2.amazonaws.com")
        && url.path().starts_with("/secure.notion-static.com/"))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn image_magic_and_url_allowlist() {
        assert_eq!(image_content_type(b"\x89PNG\r\n\x1a\n"), Some("image/png"));
        assert_eq!(image_content_type(b"not image"), None);
        assert!(trusted_file_url(
            "https://prod-files-secure.s3.us-west-2.amazonaws.com/a?x=1"
        ));
        assert!(trusted_file_url(
            "https://s3.us-west-2.amazonaws.com/secure.notion-static.com/a"
        ));
        for value in [
            "http://prod-files-secure.s3.us-west-2.amazonaws.com/a",
            "https://evil.test/a",
            "https://evil@prod-files-secure.s3.us-west-2.amazonaws.com/a",
            "https://prod-files-secure.s3.us-west-2.amazonaws.com/a%2Fb",
            "https://prod-files-secure.s3.us-west-2.amazonaws.com/a#x",
        ] {
            assert!(!trusted_file_url(value), "{value}");
        }
    }
}
