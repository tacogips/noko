//! Explicit readiness for a grant scoped to a dedicated synthetic Webhooky source.

use std::time::Duration;

use noko_plugin_webhooky_core::{Config, WebhookyError};
use noko_plugin_webhooky_stream::wait_until_ready;
use url::Url;
use zeroize::Zeroizing;

fn pinned_staging_origin(base: &str, allowed_authority: &str) -> bool {
    let Some((scheme, authority_and_path)) = base.split_once("://") else {
        return false;
    };
    if !matches!(scheme, "https" | "wss")
        || authority_and_path
            .strip_suffix('/')
            .unwrap_or(authority_and_path)
            != allowed_authority
        || !allowed_authority
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b':'))
        || allowed_authority.ends_with(':')
    {
        return false;
    }
    Url::parse(base).is_ok_and(|url| {
        url.domain().is_some_and(|host| {
            host.split('.').all(|label| {
                label
                    .as_bytes()
                    .first()
                    .is_some_and(u8::is_ascii_alphanumeric)
                    && label
                        .as_bytes()
                        .last()
                        .is_some_and(u8::is_ascii_alphanumeric)
            })
        }) && url.path() == "/"
            && url.port() != Some(0)
    })
}

#[test]
fn staging_pin_checks_scheme_authority_and_url_shape() {
    const AUTHORITY: &str = "relay-staging.example.test:8443";
    for scheme in ["wss", "https"] {
        assert!(pinned_staging_origin(
            &format!("{scheme}://{AUTHORITY}"),
            AUTHORITY
        ));
        assert!(pinned_staging_origin(
            &format!("{scheme}://{AUTHORITY}/"),
            AUTHORITY
        ));
    }
    for url in [
        "ws://relay-staging.example.test:8443",
        "wss://relay-staging.example.test:8444",
        "wss://relay-staging.example.test:8443/private",
        "wss://relay-staging.example.test:8443/?credential=fixture",
        "wss://relay-staging.example.test:8443/#fixture",
        "wss://@relay-staging.example.test:8443/",
        "wss://relay-staging.example.test.evil:8443",
    ] {
        assert!(!pinned_staging_origin(url, AUTHORITY));
    }
    for bad_authority in [
        "user@relay.example.test",
        "127.0.0.1",
        "relay.example.test:",
        "relay.example.test:0",
    ] {
        assert!(!pinned_staging_origin(
            &format!("wss://{bad_authority}"),
            bad_authority
        ));
    }
}

#[tokio::test]
#[ignore = "requires explicit staging authority and credentials for a synthetic Webhooky source"]
async fn live_webhooky_stream_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_WEBHOOKY").as_deref() == Ok("1"),
        "live Webhooky test requires NOKO_TEST_LIVE_WEBHOOKY=1"
    );
    let base = std::env::var("NOKO_TEST_WEBHOOKY_BASE_URL")
        .unwrap_or_else(|_| panic!("live Webhooky test requires NOKO_TEST_WEBHOOKY_BASE_URL"));
    let allowed_authority =
        std::env::var("NOKO_TEST_WEBHOOKY_ALLOWED_AUTHORITY").unwrap_or_else(|_| {
            panic!("live Webhooky test requires NOKO_TEST_WEBHOOKY_ALLOWED_AUTHORITY")
        });
    assert!(
        pinned_staging_origin(&base, &allowed_authority),
        "live Webhooky base URL must be an HTTPS or WSS origin matching the staging authority"
    );
    let fetch_uuid = std::env::var("NOKO_TEST_WEBHOOKY_FETCH_UUID")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live Webhooky test requires NOKO_TEST_WEBHOOKY_FETCH_UUID"));
    assert!(
        !fetch_uuid.is_empty()
            && fetch_uuid
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_')),
        "NOKO_TEST_WEBHOOKY_FETCH_UUID must contain a synthetic source identifier"
    );
    let credential = std::env::var("NOKO_TEST_WEBHOOKY_CREDENTIAL")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live Webhooky test requires NOKO_TEST_WEBHOOKY_CREDENTIAL"));
    let (key, secret) = credential
        .split_once(':')
        .filter(|(key, secret)| {
            !key.is_empty()
                && !secret.is_empty()
                && !secret.contains(':')
                && key
                    .bytes()
                    .chain(secret.bytes())
                    .all(|byte| byte.is_ascii_graphic())
        })
        .unwrap_or_else(|| panic!("NOKO_TEST_WEBHOOKY_CREDENTIAL must contain key:secret"));

    let mut config = Config::new(base, key.to_owned(), secret.to_owned());
    config.timeout = Duration::from_secs(15);
    match wait_until_ready(&config, &fetch_uuid).await {
        Ok(()) => {}
        Err(WebhookyError::StreamClosedByServer) => {
            panic!("live Webhooky rejected the subscription")
        }
        Err(_) => panic!("live Webhooky did not reach readiness"),
    }
}
