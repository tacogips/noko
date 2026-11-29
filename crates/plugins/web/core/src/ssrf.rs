//! Public address checks corresponding to the WebPublicIpGuard model.
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

/// Rejection reason for a public network request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SsrfPolicyError {
    EmptyAddrs,
    TooManyAddrs,
    NonPublic,
    UnguardableBackend,
    UnguardableDelegatedBackend,
    PrivateNetworkForbidden,
    RedirectRefused,
    RedirectLimitExceeded,
    HttpsDowngrade,
    UserinfoForbidden,
    CrossOriginApiKeyRefused,
}

/// Return whether an IPv4 address meets the formal public-Web predicate.
#[must_use]
pub fn is_public_ipv4(ip: Ipv4Addr) -> bool {
    let [a, b, c, d] = ip.octets();
    !(a == 0
        || a == 10
        || (a == 100 && (64..=127).contains(&b))
        || a == 127
        || (a == 169 && b == 254)
        || (a == 172 && (16..=31).contains(&b))
        || (a == 192 && b == 0 && c == 0 && d != 9 && d != 10)
        || (a == 192 && b == 0 && c == 2)
        || (a == 192 && b == 88 && c == 99)
        || (a == 192 && b == 168)
        || (a == 198 && (b == 18 || b == 19))
        || (a == 198 && b == 51 && c == 100)
        || (a == 203 && b == 0 && c == 113)
        || a >= 224)
}

/// Return whether an IPv6 address meets the formal public-Web predicate.
#[must_use]
pub fn is_public_ipv6(ip: Ipv6Addr) -> bool {
    if let Some(ip) = ip.to_ipv4_mapped() {
        return is_public_ipv4(ip);
    }
    let [h0, h1, ..] = ip.segments();
    (h0 & 0xe000) == 0x2000
        && !(h0 == 0x2001 && h1 < 0x0200)
        && !(h0 == 0x2001 && h1 == 0x0db8)
        && h0 != 0x2002
        && !(h0 == 0x3fff && h1 < 0x1000)
}

/// Apply the appropriate address-family predicate.
#[must_use]
pub fn is_public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => is_public_ipv4(ip),
        IpAddr::V6(ip) => is_public_ipv6(ip),
    }
}

/// Validate every DNS result and return the address to pin.
pub fn check_all_addrs(addrs: &[IpAddr]) -> Result<IpAddr, SsrfPolicyError> {
    let Some(&first) = addrs.first() else {
        return Err(SsrfPolicyError::EmptyAddrs);
    };
    if addrs.len() > 128 {
        return Err(SsrfPolicyError::TooManyAddrs);
    }
    if !addrs.iter().copied().all(is_public_ip) {
        return Err(SsrfPolicyError::NonPublic);
    }
    Ok(first)
}

/// Execution context used to select permissible backends.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExecContext {
    WorkflowPlugin,
    StandaloneCli { allow_private: bool },
}
/// A direct connection, local browser, or delegated hosted scraper.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BackendKind {
    DirectHttp,
    LocalBrowser { guarded_proxy: bool },
    HostedScraper,
}

/// Check backend policy before launching or connecting.
pub fn check_backend(
    ctx: ExecContext,
    backend: BackendKind,
    allow_private: bool,
) -> Result<(), SsrfPolicyError> {
    if ctx == ExecContext::WorkflowPlugin {
        if allow_private {
            return Err(SsrfPolicyError::PrivateNetworkForbidden);
        }
        match backend {
            BackendKind::LocalBrowser {
                guarded_proxy: false,
            } => return Err(SsrfPolicyError::UnguardableBackend),
            BackendKind::HostedScraper => return Err(SsrfPolicyError::UnguardableDelegatedBackend),
            _ => {}
        }
    }
    Ok(())
}

/// Remove credentials on cross-origin redirects and sensitive referrers on all redirects.
pub fn strip_cross_origin_headers(
    headers: &mut http::HeaderMap,
    same_origin: bool,
    sensitive_referrer: bool,
) {
    if !same_origin {
        for name in [
            "authorization",
            "proxy-authorization",
            "cookie",
            "x-api-key",
            "referer",
        ] {
            headers.remove(name);
        }
    } else if sensitive_referrer {
        headers.remove("referer");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use std::str::FromStr;
    fn ip(s: &str) -> IpAddr {
        IpAddr::from_str(s).unwrap()
    }
    #[test]
    fn blocked_ranges_and_exceptions() {
        for value in [
            "0.1.1.1",
            "10.0.0.1",
            "100.64.0.1",
            "127.0.0.1",
            "169.254.1.1",
            "172.16.0.1",
            "192.0.0.1",
            "192.0.2.1",
            "192.88.99.1",
            "192.168.0.1",
            "198.18.0.1",
            "198.51.100.1",
            "203.0.113.1",
            "224.0.0.1",
            "240.0.0.1",
            "::1",
            "fc00::1",
            "fe80::1",
            "2001:db8::1",
            "2002::1",
            "3fff:fff::1",
            "::ffff:127.0.0.1",
        ] {
            assert!(!is_public_ip(ip(value)), "{value}");
        }
        for value in ["192.0.0.9", "192.0.0.10", "8.8.8.8", "3fff:1000::1"] {
            assert!(is_public_ip(ip(value)), "{value}");
        }
    }
    #[test]
    fn dns_validation_and_backend_fail_closed() {
        let public = ip("8.8.8.8");
        assert_eq!(check_all_addrs(&[]), Err(SsrfPolicyError::EmptyAddrs));
        assert_eq!(
            check_all_addrs(&vec![public; 129]),
            Err(SsrfPolicyError::TooManyAddrs)
        );
        assert_eq!(
            check_all_addrs(&[public, ip("127.0.0.1")]),
            Err(SsrfPolicyError::NonPublic)
        );
        assert_eq!(check_all_addrs(&[public]), Ok(public));
        assert_eq!(
            check_backend(
                ExecContext::WorkflowPlugin,
                BackendKind::HostedScraper,
                false
            ),
            Err(SsrfPolicyError::UnguardableDelegatedBackend)
        );
        assert_eq!(
            check_backend(
                ExecContext::WorkflowPlugin,
                BackendKind::LocalBrowser {
                    guarded_proxy: false
                },
                false
            ),
            Err(SsrfPolicyError::UnguardableBackend)
        );
        assert_eq!(
            check_backend(ExecContext::WorkflowPlugin, BackendKind::DirectHttp, true),
            Err(SsrfPolicyError::PrivateNetworkForbidden)
        );
    }
    proptest! {
        #[test]
        fn mapped_ipv4_matches_ipv4(octets in any::<[u8; 4]>()) {
            let v4 = Ipv4Addr::from(octets);
            prop_assert_eq!(is_public_ipv6(v4.to_ipv6_mapped()), is_public_ipv4(v4));
        }
        #[test]
        fn successful_dns_pin_is_public_and_preserves_head(addrs in proptest::collection::vec(any::<[u8; 4]>(), 0..140)) {
            let ips: Vec<IpAddr> = addrs.into_iter().map(|v| IpAddr::V4(v.into())).collect();
            if let Ok(pin) = check_all_addrs(&ips) {
                prop_assert_eq!(Some(&pin), ips.first());
                prop_assert!(ips.len() <= 128);
                prop_assert!(ips.iter().copied().all(is_public_ip));
            }
        }
        #[test]
        fn mixed_private_dns_is_rejected(public in any::<[u8; 4]>()) {
            let ips = [IpAddr::V4(public.into()), ip("127.0.0.1")];
            prop_assert_eq!(check_all_addrs(&ips), Err(SsrfPolicyError::NonPublic));
        }
    }
    #[test]
    fn redirects_revalidate_and_strip_credentials() {
        let source = url::Url::parse("https://example.com/start?token=hidden").unwrap();
        let other = url::Url::parse("https://other.example/end").unwrap();
        let downgrade = url::Url::parse("http://example.com/end").unwrap();
        let public = [ip("8.8.8.8")];
        assert_eq!(
            check_redirect(WebMode::Rest, &source, &other, &public),
            Err(SsrfPolicyError::RedirectRefused)
        );
        assert_eq!(
            check_redirect(WebMode::FetchApiKeyed, &source, &other, &public),
            Err(SsrfPolicyError::CrossOriginApiKeyRefused)
        );
        assert_eq!(
            check_redirect(WebMode::FetchHttp, &source, &downgrade, &public),
            Err(SsrfPolicyError::HttpsDowngrade)
        );
        assert_eq!(
            check_redirect(WebMode::FetchHttp, &source, &other, &[ip("127.0.0.1")]),
            Err(SsrfPolicyError::NonPublic)
        );
        assert!(check_redirect_count(WebMode::StrictPublicWeb, 4).is_err());
        let mut headers = http::HeaderMap::new();
        headers.insert("authorization", http::HeaderValue::from_static("secret"));
        headers.insert(
            "referer",
            http::HeaderValue::from_static("https://example.com"),
        );
        headers.insert("accept", http::HeaderValue::from_static("text/html"));
        strip_cross_origin_headers(&mut headers, false, true);
        assert!(!headers.contains_key("authorization"));
        assert!(!headers.contains_key("referer"));
        assert!(headers.contains_key("accept"));
    }
}

/// Request policy for redirects.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WebMode {
    StrictPublicWeb,
    FetchHttp,
    FetchApiKeyed,
    Rest,
}

/// Validate one redirect and return the address to pin for its next connection.
pub fn check_redirect(
    mode: WebMode,
    from: &url::Url,
    to: &url::Url,
    addrs: &[IpAddr],
) -> Result<IpAddr, SsrfPolicyError> {
    if mode == WebMode::Rest {
        return Err(SsrfPolicyError::RedirectRefused);
    }
    if !matches!(to.scheme(), "http" | "https")
        || !to.username().is_empty()
        || to.password().is_some()
    {
        return Err(SsrfPolicyError::UserinfoForbidden);
    }
    if mode == WebMode::FetchApiKeyed && from.origin() != to.origin() {
        return Err(SsrfPolicyError::CrossOriginApiKeyRefused);
    }
    if from.scheme() == "https" && to.scheme() == "http" {
        return Err(SsrfPolicyError::HttpsDowngrade);
    }
    check_all_addrs(addrs)
}

/// Enforce the redirect count for a request mode.
pub fn check_redirect_count(mode: WebMode, count: usize) -> Result<(), SsrfPolicyError> {
    if mode == WebMode::Rest && count != 0 {
        return Err(SsrfPolicyError::RedirectRefused);
    }
    let max = if mode == WebMode::StrictPublicWeb {
        3
    } else {
        10
    };
    if count > max {
        return Err(SsrfPolicyError::RedirectLimitExceeded);
    }
    Ok(())
}
