#![forbid(unsafe_code)]

pub mod authorization;
pub mod schema;
pub mod service;
pub mod upload;

/// Maximum size accepted for mutation JSON input.
pub const MAX_JSON_SIZE: usize = 262_144;

/// Confirmation must be checked before any configuration or network access.
pub fn require_confirmation(confirmed: bool) -> Result<(), &'static str> {
    if confirmed {
        Ok(())
    } else {
        Err("CONFIRMATION_REQUIRED")
    }
}

/// Validate the exact upload authority before constructing a request.
pub fn validate_rupload_uri(raw: &str) -> Result<url::Url, &'static str> {
    let rest = raw.strip_prefix("https://").ok_or("invalid upload URI")?;
    let authority = rest
        .split(['/', '?', '#'])
        .next()
        .ok_or("invalid upload URI")?;
    if !authority.eq_ignore_ascii_case("rupload.facebook.com") {
        return Err("invalid upload URI");
    }
    let parsed = url::Url::parse(raw).map_err(|_| "invalid upload URI")?;
    if parsed.scheme() != "https"
        || parsed.host_str() != Some("rupload.facebook.com")
        || parsed.port().is_some()
        || parsed.query().is_some()
        || parsed.fragment().is_some()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return Err("invalid upload URI");
    }
    Ok(parsed)
}

/// Parse bounded JSON input before schema-specific validation.
pub fn parse_json(input: &[u8]) -> Result<serde_json::Value, &'static str> {
    if input.len() > MAX_JSON_SIZE {
        return Err("JSON input too large");
    }
    serde_json::from_slice(input).map_err(|_| "invalid JSON input")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn strict_upload_authority() {
        assert!(validate_rupload_uri("https://rupload.facebook.com/path").is_ok());
        for input in [
            "http://rupload.facebook.com/x",
            "https://other.example/x",
            "https://rupload.facebook.com:443/x",
            "https://rupload.facebook.com/x?q=1",
            "https://rupload.facebook.com/x#f",
            "https://user@rupload.facebook.com/x",
        ] {
            assert!(validate_rupload_uri(input).is_err(), "{input}");
        }
    }
    #[test]
    fn confirmation_and_json_cap() {
        assert_eq!(require_confirmation(false), Err("CONFIRMATION_REQUIRED"));
        assert!(require_confirmation(true).is_ok());
        assert!(parse_json(&vec![b' '; MAX_JSON_SIZE + 1]).is_err());
    }
}
