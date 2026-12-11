use super::*;

impl ArtifactWriter {
    /// Stage a chunk locally until its digest can be verified.
    pub async fn write_all(&mut self, bytes: &[u8]) -> io::Result<()> {
        if bytes.len() as u64 > self.remaining {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "artifact exceeds declared length",
            ));
        }
        self.staged.write_all(bytes).await?;
        self.digest.update(bytes);
        self.remaining -= bytes.len() as u64;
        Ok(())
    }
    /// Verify the artifact, then open and write its stream.
    pub async fn finish(mut self) -> io::Result<()> {
        if self.remaining != 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "incomplete artifact",
            ));
        }
        crate::framing::check_digest(self.digest, &self.header.sha256)?;
        let mut stream = tokio::time::timeout(
            self.connection.limits.handler_timeout,
            self.connection.open_stream(StreamClass::Artifact),
        )
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "artifact open timed out"))??;
        tokio::time::timeout(self.connection.limits.handler_timeout, async {
            let _permit = self.connection.gate.data().await?;
            crate::framing::write_artifact_header(
                &mut stream,
                &self.header,
                tokio::time::Instant::now() + self.connection.limits.control_write_timeout,
            )
            .await
        })
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "artifact header timed out"))??;
        use tokio::io::AsyncSeekExt as _;
        self.staged.seek(std::io::SeekFrom::Start(0)).await?;
        let mut buffer = [0u8; 64 * 1024];
        loop {
            let n = self.staged.read(&mut buffer).await?;
            if n == 0 {
                break;
            }
            tokio::time::timeout(self.connection.limits.handler_timeout, async {
                let _permit = self.connection.gate.data().await?;
                stream.write_all(&buffer[..n]).await
            })
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "artifact write timed out"))??;
        }
        tokio::time::timeout(self.connection.limits.handler_timeout, stream.shutdown())
            .await
            .map_err(|_| {
                io::Error::new(io::ErrorKind::TimedOut, "artifact shutdown timed out")
            })??;
        if matches!(
            self.header.purpose,
            crate::framing::ArtifactPurpose::Bundle
                | crate::framing::ArtifactPurpose::Workspace
                | crate::framing::ArtifactPurpose::Patch
        ) {
            let mut ack = [0u8; 1];
            tokio::time::timeout(
                self.connection.limits.handler_timeout,
                stream.read_exact(&mut ack),
            )
            .await
            .map_err(|_| {
                io::Error::new(
                    io::ErrorKind::TimedOut,
                    "bundle publication acknowledgement timed out",
                )
            })??;
            if ack[0] != 1 {
                return Err(io::Error::other("bundle publication rejected"));
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn notify_times_out_waiting_for_gate_and_releases_queue() {
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let store = HandshakeStore::open(&root, NodeRole::Sub, "sub").unwrap();
        let limits = MeshLimits {
            control_write_timeout: std::time::Duration::from_millis(100),
            ..MeshLimits::default()
        };
        let (stream, _peer) = tokio::io::duplex(1024 * 1024);
        let conn = MeshConnection::from_stream(
            stream,
            NodeRole::Sub,
            "peer".parse().unwrap(),
            store,
            limits,
        )
        .unwrap();
        let held = conn.gate.control().await.unwrap();
        let result = conn
            .notify(WireMethod::AgentHeartbeat, serde_json::json!({"epoch": 1}))
            .await;
        assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::TimedOut);
        drop(held);
        conn.notify(WireMethod::AgentHeartbeat, serde_json::json!({"epoch": 1}))
            .await
            .unwrap();
    }
}
