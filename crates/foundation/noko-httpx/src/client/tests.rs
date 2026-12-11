use super::*;
use crate::PublicIpGuard;
use std::{io, sync::Mutex};

fn address(value: &str) -> SocketAddr {
    value.parse().unwrap()
}

#[test]
fn default_tls_config_is_built_once_and_shared() {
    let first = HttpxClient::default().tls_config();
    let second = HttpxClient::new(ClientOptions::default()).tls_config();
    assert!(Arc::ptr_eq(&first, &second));
}

#[test]
fn custom_tls_config_is_honoured_over_the_cached_default() {
    let default = HttpxClient::default().tls_config();
    let custom = Arc::new(
        rustls::ClientConfig::builder()
            .with_root_certificates(rustls::RootCertStore::empty())
            .with_no_client_auth(),
    );
    let client = HttpxClient::new(ClientOptions {
        tls_config: Some(custom.clone()),
        ..Default::default()
    });
    assert!(Arc::ptr_eq(&client.tls_config(), &custom));
    assert!(!Arc::ptr_eq(&client.tls_config(), &default));
    assert!(Arc::ptr_eq(&HttpxClient::default().tls_config(), &default));
}

#[tokio::test]
async fn one_rejected_address_prevents_every_dial() {
    let public = address("93.184.216.34:443");
    let private = address("10.0.0.1:443");
    for addrs in [[public, private], [private, public]] {
        let dialed = Mutex::new(Vec::new());
        let result = dial_validated(Some(&PublicIpGuard), &test_url(), &addrs, |addr| {
            dialed.lock().unwrap().push(addr);
            async { Ok(()) }
        })
        .await;
        assert!(
            matches!(result, Err(HttpxError::SsrfBlocked { ip }) if ip == private.ip()),
            "{result:?}"
        );
        assert!(dialed.lock().unwrap().is_empty(), "{addrs:?}");
    }
}

#[tokio::test]
async fn accepted_addresses_are_dialed_in_order_until_one_connects() {
    let first = address("93.184.216.34:443");
    let second = address("93.184.216.35:443");
    let dialed = Mutex::new(Vec::new());
    let result = dial_validated(
        Some(&PublicIpGuard),
        &test_url(),
        &[first, second],
        |addr| {
            dialed.lock().unwrap().push(addr);
            async move {
                if addr == first {
                    Err(io::Error::from(io::ErrorKind::ConnectionRefused))
                } else {
                    Ok(addr)
                }
            }
        },
    )
    .await;
    assert_eq!(result.unwrap().unwrap(), second);
    assert_eq!(*dialed.lock().unwrap(), [first, second]);
}

#[tokio::test]
async fn dial_failures_report_the_last_error_or_an_empty_resolution() {
    let refused = dial_validated(None, &test_url(), &[address("127.0.0.1:1")], |_| async {
        Err::<(), _>(io::Error::from(io::ErrorKind::ConnectionRefused))
    })
    .await;
    assert_eq!(
        refused.unwrap().unwrap_err().kind(),
        io::ErrorKind::ConnectionRefused
    );
    let empty = dial_validated(None, &test_url(), &[], |_| async { Ok(()) }).await;
    assert_eq!(
        empty.unwrap().unwrap_err().kind(),
        io::ErrorKind::InvalidInput
    );
}

fn test_url() -> Url {
    Url::parse("http://example.invalid/").unwrap()
}
