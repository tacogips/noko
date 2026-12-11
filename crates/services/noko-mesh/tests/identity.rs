use noko_mesh::identity::{
    IdentityError, ListenPolicy, PeerIdentityResolver, StaticPeerResolver,
    TailscaleLocalApiResolver,
};
use std::{collections::BTreeMap, net::SocketAddr, path::PathBuf, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixListener,
};

fn address(value: &str) -> SocketAddr {
    value.parse().unwrap()
}

async fn fake(
    response: Vec<u8>,
    delay: Duration,
    remote: SocketAddr,
) -> (tempfile::TempDir, PathBuf, tokio::task::JoinHandle<()>) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("tailscaled.sock");
    let listener = UnixListener::bind(&path).unwrap();
    let task = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut request = [0; 2048];
        let count = stream.read(&mut request).await.unwrap();
        let request = std::str::from_utf8(&request[..count]).unwrap();
        let encoded = remote
            .to_string()
            .replace(':', "%3A")
            .replace('[', "%5B")
            .replace(']', "%5D");
        assert!(request.starts_with(&format!(
            "GET /localapi/v0/whois?addr={encoded} HTTP/1.1\r\n"
        )));
        assert!(
            request
                .to_ascii_lowercase()
                .contains("host: local-tailscaled.sock\r\n")
        );
        tokio::time::sleep(delay).await;
        let _ = stream.write_all(&response).await;
    });
    (dir, path, task)
}

fn response(status: &str, body: &str) -> Vec<u8> {
    format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    )
    .into_bytes()
}

async fn lookup(
    response: Vec<u8>,
    timeout: Duration,
    delay: Duration,
) -> Result<noko_mesh::ids::TailcatPeerId, IdentityError> {
    let (_dir, path, task) = fake(response, delay, address("100.64.0.1:1234")).await;
    let result = TailscaleLocalApiResolver::new(path)
        .unwrap()
        .with_timeout(timeout)
        .resolve(address("100.64.0.1:1234"))
        .await;
    task.await.unwrap();
    result
}

#[tokio::test]
async fn whois_maps_stable_id() {
    let result = lookup(
        response("200 OK", r#"{"Node":{"StableID":"node-123"}}"#),
        Duration::from_secs(1),
        Duration::ZERO,
    )
    .await
    .unwrap();
    assert_eq!(result.to_string(), "node-123");
}

#[tokio::test]
async fn whois_missing_stable_id_fails_closed() {
    for body in [
        r#"{"Node":{}}"#,
        r#"{"Node":{"StableID":""}}"#,
        r#"{"Node":{"StableID":"bad id"}}"#,
    ] {
        assert_eq!(
            lookup(
                response("200 OK", body),
                Duration::from_secs(1),
                Duration::ZERO
            )
            .await,
            Err(IdentityError::Unverified)
        );
    }
}

#[tokio::test]
async fn whois_non_200_fails_closed() {
    for status in ["403 Forbidden", "500 Internal Server Error"] {
        assert_eq!(
            lookup(
                response(status, r#"{"Node":{"StableID":"node-123"}}"#),
                Duration::from_secs(1),
                Duration::ZERO
            )
            .await,
            Err(IdentityError::Unverified)
        );
    }
}

#[tokio::test]
async fn whois_oversized_body_rejected() {
    let body = format!(
        r#"{{"Node":{{"StableID":"node-123"}},"pad":"{}"}}"#,
        "x".repeat(70_000)
    );
    assert_eq!(
        lookup(
            response("200 OK", &body),
            Duration::from_secs(1),
            Duration::ZERO
        )
        .await,
        Err(IdentityError::Unverified)
    );
}

#[tokio::test]
async fn whois_timeout_fails_closed() {
    let remote = address("100.64.0.1:1234");
    let (_dir, path, task) = fake(
        response("200 OK", r#"{"Node":{"StableID":"node-123"}}"#),
        Duration::from_millis(500),
        remote,
    )
    .await;
    let result = TailscaleLocalApiResolver::new(path)
        .unwrap()
        .with_timeout(Duration::from_millis(10))
        .resolve(remote)
        .await;
    assert_eq!(result, Err(IdentityError::Unverified));
    task.await.unwrap();
}

#[tokio::test]
async fn whois_maps_ipv6_remote() {
    let remote = address("[fd7a:115c:a1e0::1]:9000");
    let (_dir, path, task) = fake(
        response("200 OK", r#"{"Node":{"StableID":"node-123"}}"#),
        Duration::ZERO,
        remote,
    )
    .await;
    let result = TailscaleLocalApiResolver::new(path)
        .unwrap()
        .resolve(remote)
        .await
        .unwrap();
    task.await.unwrap();
    assert_eq!(result.to_string(), "node-123");
}

#[test]
fn relative_socket_path_rejected() {
    assert!(TailscaleLocalApiResolver::new(PathBuf::from("relative.sock")).is_err());
}

#[test]
fn non_tailnet_source_rejected() {
    let tailnet = ListenPolicy::Tailnet {
        bind: address("100.64.0.1:80"),
    };
    for ip in ["127.0.0.1:80", "100.128.0.1:80", "[fd7a:115c:a1e1::1]:80"] {
        assert!(tailnet.admit_source(address(ip)).is_err());
    }
    for ip in [
        "100.64.0.1:80",
        "100.127.255.255:80",
        "[fd7a:115c:a1e0::1]:80",
        "[::ffff:100.64.0.1]:80",
    ] {
        assert!(tailnet.admit_source(address(ip)).is_ok());
    }
    assert!(
        ListenPolicy::Loopback
            .admit_source(address("127.0.0.1:80"))
            .is_ok()
    );
    assert!(
        ListenPolicy::Loopback
            .admit_source(address("[::1]:80"))
            .is_ok()
    );
    assert!(
        ListenPolicy::Loopback
            .admit_source(address("[::ffff:127.0.0.1]:80"))
            .is_ok()
    );
    assert!(
        ListenPolicy::Tailnet {
            bind: address("[::ffff:100.64.0.1]:80")
        }
        .validate_bind()
        .is_ok()
    );
    assert!(
        ListenPolicy::Loopback
            .admit_source(address("127.0.0.2:80"))
            .is_err()
    );
}

#[test]
fn loopback_policy_validates_actual_listener() {
    assert!(
        ListenPolicy::Loopback
            .validate_listener(address("127.0.0.1:80"))
            .is_ok()
    );
    assert!(
        ListenPolicy::Loopback
            .validate_listener(address("[::1]:80"))
            .is_ok()
    );
    assert!(
        ListenPolicy::Loopback
            .validate_listener(address("100.64.0.1:80"))
            .is_err()
    );
}

#[test]
fn tailnet_policy_rejects_wildcard_and_non_tailnet_bind() {
    for ip in [
        "0.0.0.0:80",
        "[::]:80",
        "127.0.0.1:80",
        "100.63.255.255:80",
        "[fd7a:115c:a1df::1]:80",
    ] {
        assert!(
            ListenPolicy::Tailnet { bind: address(ip) }
                .validate_bind()
                .is_err()
        );
    }
    for ip in ["100.64.0.1:80", "[fd7a:115c:a1e0::1]:80"] {
        assert!(
            ListenPolicy::Tailnet { bind: address(ip) }
                .validate_bind()
                .is_ok()
        );
    }
}

#[tokio::test]
async fn static_resolver_unknown_peer_rejected() {
    let resolver = StaticPeerResolver(BTreeMap::new());
    assert_eq!(
        resolver.resolve(address("127.0.0.1:1")).await,
        Err(IdentityError::Unverified)
    );
}

#[tokio::test]
#[ignore = "requires an explicitly configured live tailnet"]
async fn live_tailscale_whois_self() {
    let Ok(path) = std::env::var("NOKO_LIVE_TAILSCALE_SOCKET") else {
        return;
    };
    // The caller supplies the local tailnet address for this opt-in check.
    let addr =
        std::env::var("NOKO_LIVE_TAILSCALE_ADDR").expect("NOKO_LIVE_TAILSCALE_ADDR is required");
    assert!(
        TailscaleLocalApiResolver::new(PathBuf::from(path))
            .unwrap()
            .resolve(address(&addr))
            .await
            .is_ok()
    );
}
