use url::{Host, Url};

/// A credential-bearing endpoint is malformed or violates the endpoint policy.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("endpoint must be HTTPS or loopback-IP HTTP, without userinfo, query, or fragment")]
pub struct EndpointError;

/// Validate an endpoint before attaching credentials or dispatching a request.
///
/// This check does not replace DNS or destination-address SSRF protections.
pub fn validate_endpoint(input: &str) -> Result<Url, EndpointError> {
    // Url normalizes empty userinfo away, so check the original authority too.
    let authority = input
        .split_once("://")
        .ok_or(EndpointError)?
        .1
        .split(['/', '?', '#', '\\'])
        .next()
        .ok_or(EndpointError)?;
    if authority.contains('@') {
        return Err(EndpointError);
    }
    let url = Url::parse(input).map_err(|_| EndpointError)?;
    if !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || url.host().is_none()
    {
        return Err(EndpointError);
    }
    match (url.scheme(), url.host()) {
        ("https", Some(_)) => Ok(url),
        ("http", Some(Host::Ipv4(ip)))
            if ip.is_loopback() && authority.split(':').next() == Some(ip.to_string().as_str()) =>
        {
            Ok(url)
        }
        ("http", Some(Host::Ipv6(ip)))
            if ip.is_loopback() && (authority == "[::1]" || authority.starts_with("[::1]:")) =>
        {
            Ok(url)
        }
        _ => Err(EndpointError),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn endpoint_policy_rejects_unsafe_origins() {
        for input in [
            "https://example.org/path",
            "http://127.0.0.1:8080/x",
            "http://127.255.255.255/x",
            "http://[::1]/x",
        ] {
            assert!(validate_endpoint(input).is_ok(), "{input}");
        }
        for input in [
            "http://localhost",
            "http://2130706433/",
            "http://0x7f.0.0.1/",
            "http://0177.0.0.1/",
            "http://127.00.0.1/",
            "http://127.1/",
            "http://[0:0:0:0:0:0:0:1]/",
            "http://example.org",
            "https://u:p@example.org",
            "https://@example.org",
            "https://example.org?",
            "https://example.org#",
            "file:///tmp/x",
            "https:///",
            "//example.org",
        ] {
            assert!(validate_endpoint(input).is_err(), "{input}");
        }
    }

    proptest::proptest! {
        #[test]
        fn forbids_query_and_fragment(value in "[a-zA-Z0-9]{0,24}") {
            let query = format!("https://example.org/?{value}");
            let fragment = format!("https://example.org/#{value}");
            proptest::prop_assert!(validate_endpoint(&query).is_err());
            proptest::prop_assert!(validate_endpoint(&fragment).is_err());
        }
    }
}
