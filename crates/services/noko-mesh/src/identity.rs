//! Verified peer identity and listener admission policy.

use crate::ids::TailcatPeerId;
use bytes::Bytes;
use http_body_util::{BodyExt, Empty, Limited};
use hyper::{Request, StatusCode, client::conn::http1};
use hyper_util::rt::TokioIo;
use std::{
    collections::BTreeMap,
    future::Future,
    net::{IpAddr, SocketAddr},
    path::PathBuf,
    pin::Pin,
    time::Duration,
};
use tokio::net::UnixStream;

/// A future returned by an identity resolver.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Identity or listener policy could not be verified.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum IdentityError {
    /// Verification failed; the connection must be rejected.
    #[error("peer identity could not be verified")]
    Unverified,
}

/// Resolves an authenticated transport address to a stable node identity.
pub trait PeerIdentityResolver: Send + Sync {
    /// Verify the peer associated with the remote address.
    fn resolve(&self, remote: SocketAddr) -> BoxFuture<'_, Result<TailcatPeerId, IdentityError>>;
}

/// Resolver using the operator-configured local tailscaled socket.
#[derive(Debug, Clone)]
pub struct TailscaleLocalApiResolver {
    socket_path: PathBuf,
    timeout: Duration,
}

impl TailscaleLocalApiResolver {
    /// Construct a resolver, rejecting non-absolute socket paths.
    pub fn new(socket_path: PathBuf) -> Result<Self, IdentityError> {
        if !socket_path.is_absolute() {
            return Err(IdentityError::Unverified);
        }
        Ok(Self {
            socket_path,
            timeout: Duration::from_secs(3),
        })
    }

    /// Override the timeout for a complete lookup.
    #[must_use]
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    async fn lookup(&self, remote: SocketAddr) -> Result<TailcatPeerId, IdentityError> {
        let stream = UnixStream::connect(&self.socket_path)
            .await
            .map_err(|_| IdentityError::Unverified)?;
        let (mut sender, connection) = http1::handshake(TokioIo::new(stream))
            .await
            .map_err(|_| IdentityError::Unverified)?;
        let request = Request::builder()
            .method("GET")
            .uri(format!(
                "/localapi/v0/whois?addr={}",
                encode_query(&remote.to_string())
            ))
            .header("host", "local-tailscaled.sock")
            .body(Empty::<Bytes>::new())
            .map_err(|_| IdentityError::Unverified)?;
        let response_future = async {
            let response = sender
                .send_request(request)
                .await
                .map_err(|_| IdentityError::Unverified)?;
            if response.status() != StatusCode::OK {
                return Err(IdentityError::Unverified);
            }
            let body = Limited::new(response.into_body(), 64 * 1024)
                .collect()
                .await
                .map_err(|_| IdentityError::Unverified)?
                .to_bytes();
            let value: serde_json::Value =
                serde_json::from_slice(&body).map_err(|_| IdentityError::Unverified)?;
            value
                .get("Node")
                .and_then(|n| n.get("StableID"))
                .and_then(serde_json::Value::as_str)
                .ok_or(IdentityError::Unverified)?
                .parse()
                .map_err(|_| IdentityError::Unverified)
        };
        tokio::pin!(response_future);
        tokio::pin!(connection);
        tokio::select! {
            result = &mut response_future => result,
            _ = &mut connection => response_future.await,
        }
    }
}

fn encode_query(value: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut result = String::new();
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            result.push(char::from(byte));
        } else {
            result.push('%');
            result.push(char::from(HEX[usize::from(byte >> 4)]));
            result.push(char::from(HEX[usize::from(byte & 15)]));
        }
    }
    result
}

impl PeerIdentityResolver for TailscaleLocalApiResolver {
    fn resolve(&self, remote: SocketAddr) -> BoxFuture<'_, Result<TailcatPeerId, IdentityError>> {
        Box::pin(async move {
            tokio::time::timeout(self.timeout, self.lookup(remote))
                .await
                .map_err(|_| IdentityError::Unverified)?
        })
    }
}

/// An address-to-identity map for tests.
#[derive(Debug, Clone, Default)]
pub struct StaticPeerResolver(pub BTreeMap<IpAddr, TailcatPeerId>);

impl PeerIdentityResolver for StaticPeerResolver {
    fn resolve(&self, remote: SocketAddr) -> BoxFuture<'_, Result<TailcatPeerId, IdentityError>> {
        Box::pin(async move {
            self.0
                .get(&remote.ip())
                .cloned()
                .ok_or(IdentityError::Unverified)
        })
    }
}

/// Defines permitted listener and source addresses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ListenPolicy {
    /// Bind to an address assigned to the tailnet.
    Tailnet { bind: SocketAddr },
    /// For tests only; composition must never construct this policy.
    /// P7-E90 checks this restriction with `rg`.
    Loopback,
}

fn is_tailnet(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            let octets = ip.octets();
            octets[0] == 100 && (64..=127).contains(&octets[1])
        }
        IpAddr::V6(ip) => {
            let segments = ip.segments();
            segments[0..3] == [0xfd7a, 0x115c, 0xa1e0]
        }
    }
}

impl ListenPolicy {
    /// Validate the configured bind address.
    pub fn validate_bind(&self) -> Result<(), IdentityError> {
        match self {
            Self::Tailnet { bind } if !is_tailnet(bind.ip().to_canonical()) => {
                Err(IdentityError::Unverified)
            }
            _ => Ok(()),
        }
    }

    /// Validate the actual listener address against this policy.
    pub fn validate_listener(&self, listen: SocketAddr) -> Result<(), IdentityError> {
        self.validate_bind()?;
        match self {
            Self::Tailnet { bind } if *bind != listen => Err(IdentityError::Unverified),
            Self::Loopback if !listen.ip().to_canonical().is_loopback() => {
                Err(IdentityError::Unverified)
            }
            _ => Ok(()),
        }
    }

    /// Reject a source outside the policy's permitted range.
    pub fn admit_source(&self, remote: SocketAddr) -> Result<(), IdentityError> {
        let allowed = match self {
            Self::Tailnet { .. } => is_tailnet(remote.ip().to_canonical()),
            Self::Loopback => match remote.ip().to_canonical() {
                IpAddr::V4(ip) => ip == std::net::Ipv4Addr::LOCALHOST,
                IpAddr::V6(ip) => ip == std::net::Ipv6Addr::LOCALHOST,
            },
        };
        if allowed {
            Ok(())
        } else {
            Err(IdentityError::Unverified)
        }
    }
}
