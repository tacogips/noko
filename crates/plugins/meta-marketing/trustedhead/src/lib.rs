#![forbid(unsafe_code)]
//! Trusted-head protocol and authenticated Unix client.

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

#[cfg(unix)]
pub mod server;

use serde::{Deserialize, Serialize};
use std::io;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// Largest allowed encoded request or response.
pub const MAX_FRAME: usize = 8192;

/// Versioned trusted-head requests.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "operation", rename_all = "camelCase", deny_unknown_fields)]
pub enum Request {
    /// Read the current head.
    ReadHead { schema: u8 },
    /// Replace the head only if it matches the expected value.
    CompareAndSetHead {
        schema: u8,
        expected: Option<String>,
        next: String,
    },
}

/// Response to a trusted-head request.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Response {
    /// Whether the operation succeeded.
    pub ok: bool,
    /// Head observed after the operation, if one exists.
    pub head: Option<String>,
}

/// Read a bounded, big-endian length-prefixed frame.
pub async fn read_frame<R: AsyncRead + Unpin>(reader: &mut R) -> io::Result<Vec<u8>> {
    let len = reader.read_u32().await? as usize;
    if !(1..=MAX_FRAME).contains(&len) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid frame length",
        ));
    }
    let mut bytes = vec![0; len];
    reader.read_exact(&mut bytes).await?;
    Ok(bytes)
}

/// Write a bounded, big-endian length-prefixed frame.
pub async fn write_frame<W: AsyncWrite + Unpin>(writer: &mut W, bytes: &[u8]) -> io::Result<()> {
    if !(1..=MAX_FRAME).contains(&bytes.len()) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid frame length",
        ));
    }
    writer.write_u32(bytes.len() as u32).await?;
    writer.write_all(bytes).await?;
    writer.flush().await
}

/// Reject same-UID peers and peers other than the configured UID.
pub fn verify_peer(local_uid: u32, expected_peer_uid: u32, actual_peer_uid: u32) -> io::Result<()> {
    if local_uid == expected_peer_uid || actual_peer_uid != expected_peer_uid {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "peer denied",
        ));
    }
    Ok(())
}

/// Connect and verify the broker's kernel-provided UID before sending a request.
#[cfg(unix)]
pub async fn request(
    socket: &std::path::Path,
    broker_uid: u32,
    request: &Request,
) -> io::Result<Response> {
    let mut stream = tokio::net::UnixStream::connect(socket).await?;
    verify_peer(
        rustix::process::geteuid().as_raw(),
        broker_uid,
        stream.peer_cred()?.uid(),
    )?;
    let bytes = serde_json::to_vec(request).map_err(io::Error::other)?;
    write_frame(&mut stream, &bytes).await?;
    serde_json::from_slice(&read_frame(&mut stream).await?).map_err(io::Error::other)
}

/// Non-Unix platforms fail closed.
#[cfg(not(unix))]
pub async fn request(
    _socket: &std::path::Path,
    _broker_uid: u32,
    _request: &Request,
) -> io::Result<Response> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "Unix peer credentials unavailable",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn frames_are_bounded_and_round_trip() {
        let (mut a, mut b) = tokio::io::duplex(MAX_FRAME + 4);
        write_frame(&mut a, b"abc").await.expect("write");
        assert_eq!(read_frame(&mut b).await.expect("read"), b"abc");
        assert!(write_frame(&mut a, &[]).await.is_err());
        assert!(write_frame(&mut a, &vec![0; MAX_FRAME + 1]).await.is_err());
        a.write_u32(0).await.expect("header");
        assert!(read_frame(&mut b).await.is_err());
    }

    #[test]
    fn peer_policy_requires_distinct_expected_uid() {
        assert!(verify_peer(10, 11, 11).is_ok());
        assert!(verify_peer(10, 10, 10).is_err());
        assert!(verify_peer(10, 11, 12).is_err());
    }

    #[test]
    fn protocol_rejects_extra_fields() {
        assert!(
            serde_json::from_str::<Request>(r#"{"operation":"readHead","schema":1,"extra":true}"#)
                .is_err()
        );
    }
}
