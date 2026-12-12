#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;

pub mod articles;
pub mod attachments;
pub mod direct_messages;
mod http_send;
pub mod lists;
pub mod media;
pub mod mutations;
pub mod oauth1;
pub mod openapi_writes;
pub mod runtime;
pub mod social;
pub mod stream_rules;
pub mod upload;

fn is_loopback_origin(base: &url::Url) -> bool {
    match base.host() {
        Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
        Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
        _ => false,
    }
}

#[cfg(test)]
mod origin_tests {
    #[test]
    fn literal_loopback_ip_origins() {
        for (origin, expected) in [
            ("http://127.0.0.1:1234", true),
            // The URL parser canonicalizes these numeric spellings to 127.0.0.1.
            ("http://2130706433:1234", true),
            ("http://0x7f.1:1234", true),
            ("http://[::1]:1234", true),
            ("http://localhost:1234", false),
            ("http://example.com", false),
        ] {
            assert_eq!(
                super::is_loopback_origin(&url::Url::parse(origin).unwrap()),
                expected,
                "{origin}"
            );
        }
    }
}
