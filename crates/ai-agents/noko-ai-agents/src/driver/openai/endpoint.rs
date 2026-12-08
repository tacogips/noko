//! Admission of a vendor base URL before a credential is attached to it.
use crate::core::AgentError;
use crate::driver::httpturn::Destination;
use noko_httpx::{IpGuard, PublicIpGuard};
use url::{Host, Url};

/// Classify `base` and return the addresses its connection may use.
///
/// HTTPS to a public destination is always admitted. A loopback destination,
/// over HTTP or HTTPS, needs the host-constructed transport's opt-in. Nothing
/// else is admitted. The rejected URL is never echoed because it may carry a
/// secret.
pub(super) fn admit(base: &str, loopback_admitted: bool) -> Result<Destination, AgentError> {
    let rejected = |reason: &str| AgentError::InvalidParams(format!("invalid base URL: {reason}"));
    let url = Url::parse(base).map_err(|_| rejected("not an absolute URL"))?;
    // URL parsing drops an empty userinfo component, so inspect the raw authority.
    let raw_userinfo = base
        .split_once("://")
        .and_then(|(_, rest)| rest.split(['/', '?', '#']).next())
        .is_some_and(|authority| authority.contains('@'));
    if raw_userinfo || !url.username().is_empty() || url.password().is_some() {
        return Err(rejected("userinfo is not allowed"));
    }
    if url.query().is_some() || url.fragment().is_some() {
        return Err(rejected("query and fragment are not allowed"));
    }
    let (loopback, literal) = match url.host() {
        Some(Host::Domain(host)) => (host.eq_ignore_ascii_case("localhost"), None),
        Some(Host::Ipv4(ip)) => (ip.is_loopback(), Some(ip.into())),
        Some(Host::Ipv6(ip)) => (ip.is_loopback(), Some(ip.into())),
        None => return Err(rejected("a host is required")),
    };
    if loopback {
        return match url.scheme() {
            "http" | "https" if loopback_admitted => Ok(Destination::Loopback),
            _ => Err(rejected("loopback is not admitted by this host")),
        };
    }
    if url.scheme() != "https" {
        return Err(rejected("HTTPS is required"));
    }
    if literal.is_some_and(|ip| PublicIpGuard.validate_ip(ip).is_err()) {
        return Err(rejected("the address is not publicly routable"));
    }
    Ok(Destination::Public)
}

#[cfg(test)]
mod tests {
    use super::*;

    const PUBLIC_ONLY: [&str; 6] = [
        "https://api.openai.com/v1",
        "https://api.anthropic.com/v1",
        "https://generativelanguage.googleapis.com/v1beta",
        "https://openrouter.ai/api/v1",
        "https://api.cursor.com/v0",
        "https://models.example.com:8443/v1",
    ];
    const LOOPBACK: [&str; 5] = [
        "http://localhost:11434/v1",
        "http://127.0.0.1:8080",
        "http://127.9.9.9",
        "http://[::1]:8080/v1",
        "https://localhost/v1",
    ];
    const NEVER: [&str; 17] = [
        "http://api.openai.com/v1",
        "http://example.com",
        "http://10.0.0.1/v1",
        "http://192.168.1.2/v1",
        "http://169.254.169.254/latest",
        "https://10.0.0.1/v1",
        "https://172.16.0.1/v1",
        "https://192.168.1.2/v1",
        "https://169.254.169.254/latest",
        "https://[fd00::1]/v1",
        "https://[::ffff:127.0.0.1]/v1",
        "https://user:secret@api.openai.com/v1",
        "https://@api.openai.com/v1",
        "http://user@127.0.0.1/v1",
        "ftp://api.openai.com",
        "https://api.openai.com/v1?key=secret",
        "not a url",
    ];

    #[test]
    fn default_requires_public_https() {
        for base in PUBLIC_ONLY {
            assert_eq!(admit(base, false).unwrap(), Destination::Public, "{base}");
        }
        for base in LOOPBACK.iter().chain(&NEVER) {
            assert!(admit(base, false).is_err(), "{base}");
        }
    }

    #[test]
    fn opt_in_adds_loopback_and_nothing_else() {
        for base in PUBLIC_ONLY {
            assert_eq!(admit(base, true).unwrap(), Destination::Public, "{base}");
        }
        for base in LOOPBACK {
            assert_eq!(admit(base, true).unwrap(), Destination::Loopback, "{base}");
        }
        for base in NEVER {
            let error = admit(base, true).unwrap_err().to_string();
            assert!(!error.contains("secret"), "{base}");
        }
    }
}
