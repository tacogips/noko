use super::super::{host_header, shared_tls_config};
use super::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// Send one request for `url` to a loopback fixture and return its `Host` lines.
async fn wire_hosts(transport: &DirectTransport, acceptor: &Acceptor, url: &str) -> Vec<String> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let acceptor = acceptor.clone();
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let mut tls = acceptor.accept(socket).await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            assert!(request.len() < 8192);
            request.push(tls.read_u8().await.unwrap());
        }
        tls.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            .await
            .unwrap();
        String::from_utf8(request)
            .unwrap()
            .lines()
            .filter_map(|line| line.split_once(": "))
            .filter(|(name, _)| name.eq_ignore_ascii_case("host"))
            .map(|(_, value)| value.to_owned())
            .collect::<Vec<_>>()
    });
    let admitted = AdmittedDestination {
        url: ::url::Url::parse(url).unwrap(),
        address,
    };
    let options = FetchOptions::default();
    tokio::time::timeout(
        Duration::from_secs(5),
        transport.send(&admitted, &options, Instant::now() + Duration::from_secs(5)),
    )
    .await
    .unwrap()
    .unwrap();
    tokio::time::timeout(Duration::from_secs(5), server)
        .await
        .unwrap()
        .unwrap()
}

type Acceptor = tokio_rustls::TlsAcceptor;

#[tokio::test]
async fn wire_host_header_follows_each_destination_port() {
    let (transport, acceptor) = trusted_fixture_tls();
    for (url, expected) in [
        ("https://safe.example:8443/first", "safe.example:8443"),
        ("https://safe.example/second", "safe.example"),
        ("https://safe.example:80/third", "safe.example:80"),
        ("https://safe.example:443/fourth", "safe.example"),
    ] {
        assert_eq!(
            wire_hosts(&transport, &acceptor, url).await,
            [expected],
            "{url}"
        );
    }
}

#[test]
fn host_header_omits_only_the_scheme_default_port() {
    for (url, expected) in [
        ("https://safe.example/", "safe.example"),
        ("https://safe.example:443/", "safe.example"),
        ("https://safe.example:80/", "safe.example:80"),
        ("http://safe.example:80/", "safe.example"),
        ("http://safe.example:443/", "safe.example:443"),
        ("https://[2606:4700::1111]/", "[2606:4700::1111]"),
        ("https://[2606:4700::1111]:443/", "[2606:4700::1111]"),
        ("https://[2606:4700::1111]:8443/", "[2606:4700::1111]:8443"),
        ("http://[2606:4700::1111]:8080/", "[2606:4700::1111]:8080"),
    ] {
        let url = ::url::Url::parse(url).unwrap();
        assert_eq!(host_header(&url).as_deref(), Some(expected), "{url}");
    }
}

#[test]
fn default_transports_share_one_tls_configuration() {
    let first = DirectTransport::default().tls_config();
    let second = DirectTransport::default().tls_config();
    assert!(Arc::ptr_eq(&first, &second));
    assert!(Arc::ptr_eq(&first, &shared_tls_config()));
}

#[test]
fn injected_tls_configuration_never_enters_the_shared_cache() {
    // Use the injected configuration first so a leaking cache would retain it.
    let (injected, _) = trusted_fixture_tls();
    let custom = injected.tls_config();
    assert!(Arc::ptr_eq(&custom, injected.config.as_ref().unwrap()));
    let shared = DirectTransport::default().tls_config();
    assert!(!Arc::ptr_eq(&custom, &shared));
    assert!(Arc::ptr_eq(&custom, &injected.tls_config()));
}
