//! Authenticated workspace artifact staging for delegated attempts.
use crate::{
    framing::{ArtifactHeader, ArtifactPurpose, MeshLimits},
    transport::{InboundCtx, MeshConnection},
};
use std::{collections::BTreeMap, io, path::Path};
use tokio::io::AsyncReadExt;

type Key = (String, u64, String, u64);
type Item = (Vec<ArtifactHeader>, tokio::time::Instant);
#[derive(Default)]
pub(crate) struct WorkspaceStaging(tokio::sync::Mutex<BTreeMap<Key, Item>>);
impl WorkspaceStaging {
    pub(crate) async fn receive(
        &self,
        ctx: &mut InboundCtx,
        peer: &str,
        epoch: u64,
        importer: &dyn crate::delegate_sub::WorkspaceImporter,
    ) -> io::Result<()> {
        let mut header: ArtifactHeader =
            serde_json::from_value(ctx.params.clone()).map_err(io::Error::other)?;
        if !matches!(
            header.purpose,
            ArtifactPurpose::Workspace | ArtifactPurpose::Patch
        ) || header.byte_len > MeshLimits::default().max_artifact_bytes
            || header.sha256.len() != 64
            || !header
                .sha256
                .bytes()
                .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
            || header
                .task_id
                .parse::<crate::ids::MeshTaskId>()
                .ok()
                .is_none_or(|id| id.origin.to_string() != peer)
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid workspace artifact",
            ));
        }
        let key = (
            peer.to_owned(),
            epoch,
            header.task_id.clone(),
            header.attempt_id,
        );
        let mut staged = self.0.lock().await;
        staged.retain(|_, (_, at)| at.elapsed() < std::time::Duration::from_secs(300));
        if !staged.contains_key(&key) && staged.len() >= 64 {
            return Err(io::Error::other("workspace staging full"));
        }
        let mut bytes = vec![0; usize::try_from(header.byte_len).map_err(io::Error::other)?];
        let stream = ctx
            .artifact
            .as_mut()
            .ok_or_else(|| io::Error::other("missing artifact"))?;
        stream.read_exact(&mut bytes).await?;
        let mut extra = [0];
        if stream.read(&mut extra).await? != 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "trailing artifact bytes",
            ));
        }
        let hash: String = ring::digest::digest(&ring::digest::SHA256, &bytes)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        if hash != header.sha256 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "workspace digest mismatch",
            ));
        }
        importer.stage_artifact(&header, &bytes)?;
        if header.purpose == ArtifactPurpose::Workspace {
            header.purpose = ArtifactPurpose::Bundle;
        }
        let (headers, at) = staged
            .entry(key)
            .or_insert_with(|| (Vec::new(), tokio::time::Instant::now()));
        headers.retain(|old| old.purpose != header.purpose);
        headers.push(header);
        *at = tokio::time::Instant::now();
        Ok(())
    }
    pub(crate) async fn get(
        &self,
        peer: &str,
        epoch: u64,
        task: &str,
        attempt: u64,
    ) -> Vec<ArtifactHeader> {
        let mut staged = self.0.lock().await;
        staged.retain(|_, (_, at)| at.elapsed() < std::time::Duration::from_secs(300));
        staged
            .get(&(peer.to_owned(), epoch, task.to_owned(), attempt))
            .map_or_else(Vec::new, |(h, _)| h.clone())
    }
}

pub(crate) async fn send(
    conn: &MeshConnection,
    task: &str,
    attempt: u64,
    path: &Path,
    purpose: ArtifactPurpose,
) -> io::Result<()> {
    if std::fs::metadata(path)?.len() > MeshLimits::default().max_artifact_bytes {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "workspace artifact too large",
        ));
    }
    let bytes = std::fs::read(path)?;
    if bytes.len() as u64 > MeshLimits::default().max_artifact_bytes {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "workspace artifact too large",
        ));
    }
    let sha256 = ring::digest::digest(&ring::digest::SHA256, &bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let header = ArtifactHeader {
        purpose,
        task_id: task.to_owned(),
        attempt_id: attempt,
        sha256,
        byte_len: bytes.len() as u64,
        media_type: "application/octet-stream".into(),
    };
    let mut stream = conn.open_artifact(&header).await?;
    stream.write_all(&bytes).await?;
    stream.finish().await
}
