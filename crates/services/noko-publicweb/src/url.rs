//! Strict, network-free HTTPS destination admission.

use crate::address::is_public_ip;
use ::url::{Host, Url};
use std::net::IpAddr;

/// Admission failure for an HTTPS destination or blocked-host configuration.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AdmissionError {
    /// The URL or its authority violates the destination policy.
    InvalidUrl,
    /// A literal IP address is not public.
    NonPublicAddress,
    /// A configured blocked host is invalid or the list is too long.
    InvalidBlockedHosts,
    /// The destination matches a configured blocked host.
    BlockedHost,
}

fn valid_dns_name(host: &str) -> bool {
    if host.len() > 253 || !host.is_ascii() {
        return false;
    }
    let name = host.strip_suffix('.').unwrap_or(host);
    name.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && label.as_bytes()[0].is_ascii_alphanumeric()
            && label.as_bytes()[label.len() - 1].is_ascii_alphanumeric()
            && label
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-')
    })
}

/// Parses a destination and checks its authority without performing DNS.
pub fn parse_destination(input: &str, blocked_hosts: &[&str]) -> Result<Url, AdmissionError> {
    if blocked_hosts.len() > 20
        || blocked_hosts
            .iter()
            .any(|host| !valid_dns_name(host) || host.bytes().any(|c| c.is_ascii_uppercase()))
    {
        return Err(AdmissionError::InvalidBlockedHosts);
    }
    if input.len() > 4096 || input.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err(AdmissionError::InvalidUrl);
    }
    let (scheme, rest) = input.split_once("://").ok_or(AdmissionError::InvalidUrl)?;
    if !scheme.eq_ignore_ascii_case("https") {
        return Err(AdmissionError::InvalidUrl);
    }
    let authority = rest
        .split(['/', '?', '#'])
        .next()
        .ok_or(AdmissionError::InvalidUrl)?;
    if authority.contains('@') || authority.contains('\\') {
        return Err(AdmissionError::InvalidUrl);
    }
    let (raw_host, port_suffix) = if let Some(bracketed) = authority.strip_prefix('[') {
        let end = bracketed.find(']').ok_or(AdmissionError::InvalidUrl)?;
        (&bracketed[..end], &bracketed[end + 1..])
    } else {
        match authority.find(':') {
            Some(end) => (&authority[..end], &authority[end..]),
            None => (authority, ""),
        }
    };
    if !port_suffix.is_empty() {
        let port = port_suffix
            .strip_prefix(':')
            .ok_or(AdmissionError::InvalidUrl)?;
        if port.is_empty()
            || !port.bytes().all(|c| c.is_ascii_digit())
            || port.parse::<u16>().ok() != Some(443)
        {
            return Err(AdmissionError::InvalidUrl);
        }
    }
    if raw_host.is_empty()
        || raw_host.len() > 253
        || !raw_host
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'.' | b':'))
    {
        return Err(AdmissionError::InvalidUrl);
    }
    let parsed = Url::parse(input).map_err(|_| AdmissionError::InvalidUrl)?;
    if parsed.scheme() != "https"
        || parsed.port_or_known_default() != Some(443)
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return Err(AdmissionError::InvalidUrl);
    }
    let host = parsed.host().ok_or(AdmissionError::InvalidUrl)?;
    if matches!(host, Host::Domain(_)) && !valid_dns_name(raw_host) {
        return Err(AdmissionError::InvalidUrl);
    }
    let host_text = parsed
        .host_str()
        .ok_or(AdmissionError::InvalidUrl)?
        .trim_end_matches('.')
        .to_ascii_lowercase();
    if blocked_hosts.iter().any(|blocked| {
        let blocked = blocked.trim_end_matches('.');
        host_text == blocked
            || host_text
                .strip_suffix(blocked)
                .is_some_and(|prefix| prefix.ends_with('.'))
    }) {
        return Err(AdmissionError::BlockedHost);
    }
    match host {
        Host::Ipv4(ip) => {
            if raw_host != ip.to_string() {
                return Err(AdmissionError::InvalidUrl);
            }
            if !is_public_ip(IpAddr::V4(ip)) {
                return Err(AdmissionError::NonPublicAddress);
            }
        }
        Host::Ipv6(ip) => {
            if !is_public_ip(IpAddr::V6(ip)) {
                return Err(AdmissionError::NonPublicAddress);
            }
        }
        Host::Domain(_) => {
            // WHATWG accepts several legacy numeric forms; never send these to DNS.
            let last = raw_host
                .trim_end_matches('.')
                .rsplit('.')
                .next()
                .unwrap_or("");
            if !last.is_empty()
                && (last.bytes().all(|c| c.is_ascii_digit())
                    || last
                        .strip_prefix("0x")
                        .or_else(|| last.strip_prefix("0X"))
                        .is_some_and(|s| !s.is_empty() && s.bytes().all(|c| c.is_ascii_hexdigit())))
            {
                return Err(AdmissionError::InvalidUrl);
            }
        }
    }
    Ok(parsed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn admits_public_https_and_denies_unsafe_literals() {
        for input in [
            "https://example.com/path?q=1",
            "HTTPS://8.8.8.8:443/",
            "https://[2606:4700::1111]/",
            "https://192.0.0.9/",
        ] {
            assert!(parse_destination(input, &[]).is_ok(), "{input}");
        }
        for input in [
            "https://127.0.0.1/",
            "https://192.0.0.8/",
            "https://[::ffff:10.0.0.1]/",
            "https://[2001:db8::1]/",
        ] {
            assert_eq!(
                parse_destination(input, &[]),
                Err(AdmissionError::NonPublicAddress),
                "{input}"
            );
        }
    }

    #[test]
    fn rejects_bad_authorities_and_legacy_numbers() {
        for input in [
            "http://example.com",
            "https://example.com:444",
            "https://user@example.com",
            "https://@example.com",
            "https://example.com\\@evil.com",
            "https://example.com\n/",
            "https://é.example/",
            "https://0x7f000001/",
            "https://127.1/",
            "https://2130706433/",
            "https://0177.0.0.1/",
            "https://8.8.8.08/",
            "https://example.com:443:443/",
        ] {
            assert!(parse_destination(input, &[]).is_err(), "{input}");
        }
        assert!(
            parse_destination(&format!("https://example.com/{}", "x".repeat(4096)), &[]).is_err()
        );
        assert!(parse_destination(&format!("https://{}.com/", "a".repeat(254)), &[]).is_err());
    }

    #[test]
    fn blocked_hosts_are_validated_and_match_label_boundaries() {
        for input in ["https://example.com", "https://SUB.Example.com./"] {
            assert_eq!(
                parse_destination(input, &["example.com"]),
                Err(AdmissionError::BlockedHost)
            );
        }
        assert!(parse_destination("https://notexample.com", &["example.com"]).is_ok());
        for bad in ["", "Example.com", "bad_host", "."] {
            assert_eq!(
                parse_destination("https://example.com", &[bad]),
                Err(AdmissionError::InvalidBlockedHosts)
            );
        }
        assert_eq!(
            parse_destination("https://example.com", &["x"; 21]),
            Err(AdmissionError::InvalidBlockedHosts)
        );
    }

    #[test]
    fn dns_labels_and_lengths_are_strict_for_both_inputs() {
        let max_label = "a".repeat(63);
        let long_label = "a".repeat(64);
        let max_name = format!("{0}.{0}.{0}.{1}", max_label, "b".repeat(61));
        let too_long = format!("{max_name}.");
        for host in [
            "node.123.example",
            "A-b.example.",
            max_label.as_str(),
            max_name.as_str(),
        ] {
            assert!(
                parse_destination(&format!("https://{host}/"), &[]).is_ok(),
                "{host}"
            );
        }
        for host in [
            ".",
            ".example",
            "a..example",
            "a.example..",
            "-a.example",
            "a-.example",
            "a_b.example",
            long_label.as_str(),
            too_long.as_str(),
        ] {
            assert_eq!(
                parse_destination(&format!("https://{host}/"), &[]),
                Err(AdmissionError::InvalidUrl),
                "{host}"
            );
            assert_eq!(
                parse_destination("https://safe.example/", &[host]),
                Err(AdmissionError::InvalidBlockedHosts),
                "{host}"
            );
        }
        assert_eq!(
            parse_destination("https://NODE.123.Example./", &["123.example."]),
            Err(AdmissionError::BlockedHost)
        );
        assert!(parse_destination("https://safe.example/", &[max_name.as_str()]).is_ok());
    }

    #[test]
    fn explicit_https_ports_must_be_valid_and_equal_443() {
        for authority in [
            "node.example:443",
            "node.example:0443",
            "[2606:4700::1111]:443",
        ] {
            assert!(
                parse_destination(&format!("https://{authority}/"), &[]).is_ok(),
                "{authority}"
            );
        }
        for authority in [
            "node.example:",
            "node.example:444",
            "node.example:65536",
            "node.example:+443",
            "node.example:443:443",
            "[2606:4700::1111]:",
            "[2606:4700::1111]:444",
            "[2606:4700::1111]extra",
        ] {
            assert_eq!(
                parse_destination(&format!("https://{authority}/"), &[]),
                Err(AdmissionError::InvalidUrl),
                "{authority}"
            );
        }
    }
}
