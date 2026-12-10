//! Bounded stream framing and integrity-checked artifact transfers.
use std::io;
use std::time::Duration;

use ring::digest::{Context, SHA256};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncSeek, AsyncSeekExt, AsyncWrite, AsyncWriteExt};
use tokio::time::{Instant, timeout_at};

/// The first byte on each mesh stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
#[serde(rename_all = "snake_case")]
pub enum StreamClass {
    Control = 1,
    Task = 2,
    Artifact = 3,
}

/// Resource bounds for a mesh connection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MeshLimits {
    pub max_frame_bytes: u32,
    pub max_artifact_bytes: u64,
    pub max_bundle_bytes: u64,
    pub max_control_streams: usize,
    pub max_data_streams: usize,
    pub control_queue_capacity: usize,
    pub data_queue_capacity: usize,
    pub control_write_timeout: Duration,
    pub handler_timeout: Duration,
}

impl Default for MeshLimits {
    fn default() -> Self {
        Self {
            max_frame_bytes: 1024 * 1024,
            max_artifact_bytes: 256 * 1024 * 1024,
            max_bundle_bytes: 8 * 1024 * 1024,
            max_control_streams: 4,
            max_data_streams: 16,
            control_queue_capacity: 64,
            data_queue_capacity: 256,
            control_write_timeout: Duration::from_secs(10),
            handler_timeout: Duration::from_secs(30),
        }
    }
}

impl MeshLimits {
    /// Reject invalid and internally inconsistent limits.
    pub fn validate(&self) -> io::Result<()> {
        if self.max_frame_bytes == 0
            || self.max_artifact_bytes == 0
            || self.max_bundle_bytes == 0
            || self.max_bundle_bytes > self.max_artifact_bytes
            || self.max_control_streams == 0
            || self.max_data_streams == 0
            || self.control_queue_capacity == 0
            || self.data_queue_capacity == 0
            || self.control_write_timeout.is_zero()
            || self.handler_timeout.is_zero()
        {
            return Err(invalid("invalid mesh limits"));
        }
        Ok(())
    }
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}
fn timed_out() -> io::Error {
    io::Error::new(io::ErrorKind::TimedOut, "mesh frame deadline exceeded")
}

/// Read a single class byte.
pub async fn read_class_tag<R: AsyncRead + Unpin + ?Sized>(
    reader: &mut R,
) -> io::Result<StreamClass> {
    match reader.read_u8().await? {
        1 => Ok(StreamClass::Control),
        2 => Ok(StreamClass::Task),
        3 => Ok(StreamClass::Artifact),
        _ => Err(invalid("unknown stream class")),
    }
}

/// Write a single class byte.
pub async fn write_class_tag<W: AsyncWrite + Unpin + ?Sized>(
    writer: &mut W,
    class: StreamClass,
) -> io::Result<()> {
    writer.write_u8(class as u8).await
}

/// Read a nonempty frame, checking its advertised size before allocating its body.
pub async fn read_frame<R: AsyncRead + Unpin + ?Sized>(
    reader: &mut R,
    limits: &MeshLimits,
    deadline: Instant,
) -> io::Result<Vec<u8>> {
    timeout_at(deadline, async {
        let len = reader.read_u32().await?;
        if len == 0 || len > limits.max_frame_bytes {
            return Err(invalid("invalid frame length"));
        }
        let mut body = vec![0; len as usize];
        reader.read_exact(&mut body).await?;
        Ok(body)
    })
    .await
    .map_err(|_| timed_out())?
}

/// Write a length-prefixed nonempty frame before the deadline.
pub async fn write_frame<W: AsyncWrite + Unpin + ?Sized>(
    writer: &mut W,
    bytes: &[u8],
    deadline: Instant,
) -> io::Result<()> {
    let len = u32::try_from(bytes.len()).map_err(|_| invalid("frame too large"))?;
    if len == 0 {
        return Err(invalid("empty frame"));
    }
    timeout_at(deadline, async {
        writer.write_u32(len).await?;
        writer.write_all(bytes).await
    })
    .await
    .map_err(|_| timed_out())?
}

/// Artifact payload purpose.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ArtifactPurpose {
    Bundle,
    Workspace,
    Output,
    Patch,
}

/// JSON header preceding raw artifact bytes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ArtifactHeader {
    pub purpose: ArtifactPurpose,
    pub task_id: String,
    pub attempt_id: u64,
    #[serde(deserialize_with = "deserialize_digest")]
    pub sha256: String,
    pub byte_len: u64,
    pub media_type: String,
}

pub(crate) fn deserialize_digest<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<String, D::Error> {
    let mut digest = String::deserialize(deserializer)?;
    validate_digest(&digest).map_err(serde::de::Error::custom)?;
    digest.make_ascii_lowercase();
    Ok(digest)
}

/// Write an artifact header as a single JSON frame.
pub async fn write_artifact_header<W: AsyncWrite + Unpin + ?Sized>(
    writer: &mut W,
    header: &ArtifactHeader,
    deadline: Instant,
) -> io::Result<()> {
    validate_digest(&header.sha256)?;
    let mut normalized = header.clone();
    normalized.sha256.make_ascii_lowercase();
    let json = serde_json::to_vec(&normalized).map_err(io::Error::other)?;
    write_frame(writer, &json, deadline).await
}

pub(crate) fn validate_digest(expected: &str) -> io::Result<()> {
    if expected.len() != 64 || !expected.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(invalid("invalid artifact digest"));
    }
    Ok(())
}

pub(crate) fn check_digest(context: Context, expected: &str) -> io::Result<()> {
    validate_digest(expected)?;
    let digest = context.finish();
    let mut hex = String::with_capacity(64);
    use std::fmt::Write as _;
    for byte in digest.as_ref() {
        let _ = write!(hex, "{byte:02x}");
    }
    if !hex.eq_ignore_ascii_case(expected) {
        return Err(invalid("artifact digest mismatch"));
    }
    Ok(())
}

fn check_length(header: &ArtifactHeader, limits: &MeshLimits) -> io::Result<()> {
    if header.byte_len > limits.max_artifact_bytes
        || (header.purpose == ArtifactPurpose::Bundle && header.byte_len > limits.max_bundle_bytes)
    {
        return Err(invalid("artifact exceeds size limit"));
    }
    Ok(())
}

/// Receive and verify an artifact before publishing it beneath a pinned root.
/// A temporary file is removed if the receive is cancelled or fails.
pub async fn recv_artifact<R: AsyncRead + Unpin + ?Sized>(
    reader: &mut R,
    header: &ArtifactHeader,
    root: &noko_fsafe::Root,
    destination: &str,
    limits: &MeshLimits,
) -> io::Result<()> {
    check_length(header, limits)?;
    validate_digest(&header.sha256)?;
    let temp = format!(".noko-artifact-{}", uuid::Uuid::now_v7());
    root.publish_seed(&temp, &[]).map_err(io::Error::other)?;
    struct Cleanup<'a> {
        root: &'a noko_fsafe::Root,
        name: String,
    }
    impl Drop for Cleanup<'_> {
        fn drop(&mut self) {
            let _ = self.root.remove_file(&self.name);
        }
    }
    let guard = Cleanup { root, name: temp };
    let mut file = tokio::fs::File::from_std(std::fs::File::from(
        root.open_private_writable_descriptor(&guard.name)
            .map_err(io::Error::other)?,
    ));
    receive_to_writer(reader, header, &mut file).await?;
    file.sync_all().await?;
    root.rename_at(&guard.name, destination)
        .map_err(io::Error::other)
}

async fn receive_to_writer<R: AsyncRead + Unpin + ?Sized>(
    reader: &mut R,
    header: &ArtifactHeader,
    sink: &mut (dyn AsyncWrite + Unpin + Send),
) -> io::Result<()> {
    validate_digest(&header.sha256)?;
    let mut remaining = header.byte_len;
    let mut buffer = [0u8; 64 * 1024];
    let mut hash = Context::new(&SHA256);
    while remaining > 0 {
        let size = remaining.min(buffer.len() as u64) as usize;
        let count = reader.read(&mut buffer[..size]).await?;
        if count == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "truncated artifact",
            ));
        }
        hash.update(&buffer[..count]);
        sink.write_all(&buffer[..count]).await?;
        remaining -= count as u64;
    }
    if reader.read(&mut buffer[..1]).await? != 0 {
        return Err(invalid("trailing artifact bytes"));
    }
    check_digest(hash, &header.sha256)?;
    Ok(())
}

/// Verify the entire source before sending any artifact bytes.
pub async fn send_artifact<
    R: AsyncRead + AsyncSeek + Unpin + ?Sized,
    W: AsyncWrite + Unpin + ?Sized,
>(
    reader: &mut R,
    header: &ArtifactHeader,
    writer: &mut W,
    limits: &MeshLimits,
) -> io::Result<()> {
    check_length(header, limits)?;
    validate_digest(&header.sha256)?;
    let start = reader.stream_position().await?;
    let mut remaining = header.byte_len;
    let mut buffer = [0u8; 64 * 1024];
    let mut hash = Context::new(&SHA256);
    while remaining > 0 {
        let size = remaining.min(buffer.len() as u64) as usize;
        let count = reader.read(&mut buffer[..size]).await?;
        if count == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "truncated artifact",
            ));
        }
        hash.update(&buffer[..count]);
        remaining -= count as u64;
    }
    if reader.read(&mut buffer[..1]).await? != 0 {
        return Err(invalid("trailing artifact bytes"));
    }
    check_digest(hash, &header.sha256)?;
    reader.seek(std::io::SeekFrom::Start(start)).await?;
    let mut limited = reader.take(header.byte_len);
    if tokio::io::copy(&mut limited, writer).await? != header.byte_len {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "artifact changed during transfer",
        ));
    }
    writer.shutdown().await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        pin::Pin,
        task::{Context as TaskContext, Poll},
    };
    use tokio::io::ReadBuf;

    struct ZeroReader(u64);
    impl AsyncRead for ZeroReader {
        fn poll_read(
            mut self: Pin<&mut Self>,
            _: &mut TaskContext<'_>,
            buf: &mut ReadBuf<'_>,
        ) -> Poll<io::Result<()>> {
            let count = self.0.min(buf.remaining() as u64) as usize;
            buf.initialize_unfilled_to(count).fill(0);
            buf.advance(count);
            self.0 -= count as u64;
            Poll::Ready(Ok(()))
        }
    }
    #[derive(Default)]
    struct ChunkCounter {
        max: usize,
        total: usize,
    }
    impl AsyncWrite for ChunkCounter {
        fn poll_write(
            mut self: Pin<&mut Self>,
            _: &mut TaskContext<'_>,
            bytes: &[u8],
        ) -> Poll<io::Result<usize>> {
            self.max = self.max.max(bytes.len());
            self.total += bytes.len();
            Poll::Ready(Ok(bytes.len()))
        }
        fn poll_flush(self: Pin<&mut Self>, _: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }
        fn poll_shutdown(self: Pin<&mut Self>, _: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }
    #[tokio::test]
    async fn receive_accepts_uppercase_digest() {
        let bytes = b"upper case digest";
        let digest = ring::digest::digest(&SHA256, bytes);
        let sha256: String = digest.as_ref().iter().map(|b| format!("{b:02X}")).collect();
        let header = ArtifactHeader {
            purpose: ArtifactPurpose::Output,
            task_id: "task".into(),
            attempt_id: 1,
            sha256,
            byte_len: bytes.len() as u64,
            media_type: "application/octet-stream".into(),
        };
        let mut sink = Vec::new();
        receive_to_writer(&mut &bytes[..], &header, &mut sink)
            .await
            .unwrap();
        assert_eq!(sink, bytes);
    }

    #[tokio::test]
    async fn large_receive_uses_fixed_size_chunks() {
        let size = 64 * 1024 * 1024;
        let mut digest = Context::new(&SHA256);
        let chunk = [0u8; 64 * 1024];
        for _ in 0..1024 {
            digest.update(&chunk);
        }
        let sha256: String = digest
            .finish()
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        let header = ArtifactHeader {
            purpose: ArtifactPurpose::Output,
            task_id: "task".into(),
            attempt_id: 1,
            sha256,
            byte_len: size,
            media_type: "application/octet-stream".into(),
        };
        let mut sink = ChunkCounter::default();
        receive_to_writer(&mut ZeroReader(size), &header, &mut sink)
            .await
            .unwrap();
        assert_eq!(sink.total, size as usize);
        assert_eq!(sink.max, 64 * 1024);
    }
}
