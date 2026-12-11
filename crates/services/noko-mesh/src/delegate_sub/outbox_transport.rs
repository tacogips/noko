//! Delivery of durable Sub messages over an authenticated mesh connection.
use std::{io, sync::Arc};

use noko_orchestrator::{ids::OutputRefId, output_ref::OutputStore};
use noko_sqlitex::Database;
use rusqlite::OptionalExtension;
use tokio::sync::Mutex;

use super::SubOutboxTransport;
use crate::{
    framing::ArtifactHeader,
    identity::BoxFuture,
    outbox::Entry,
    rpc::{EscalateParams, EscalateResult, ResultAck, ResultParams, WireMethod},
    transport::MeshConnection,
};

/// Transport for a Ready Sub connection. The database must be the database
/// backing `outputs`; all artifact bodies must have been committed there first.
pub struct MeshSubOutboxTransport {
    connection: MeshConnection,
    outputs: Arc<Mutex<OutputStore>>,
    output_db: Mutex<Database>,
    workspace: Option<Arc<dyn super::WorkspaceImporter>>,
}

impl MeshSubOutboxTransport {
    /// Create a delivery transport using the connected peer and durable output store.
    pub fn new(
        connection: MeshConnection,
        outputs: Arc<Mutex<OutputStore>>,
        output_db: Database,
    ) -> Self {
        Self {
            connection,
            outputs,
            output_db: Mutex::new(output_db),
            workspace: None,
        }
    }

    /// Attach the same importer used by the Sub executor for workspace results.
    ///
    /// Workspace-enabled compositions must call this on each transport created
    /// by their `SubOutboxFactory`; without it, patch delivery remains queued.
    #[must_use]
    pub fn with_workspace(mut self, workspace: Arc<dyn super::WorkspaceImporter>) -> Self {
        self.workspace = Some(workspace);
        self
    }

    async fn send_artifact(&self, header: &ArtifactHeader) -> io::Result<()> {
        if header.purpose == crate::framing::ArtifactPurpose::Patch {
            let workspace = self.workspace.as_ref().ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::NotFound,
                    "workspace result store unavailable",
                )
            })?;
            let bytes = workspace.read_result_artifact(header)?;
            let mut writer = self.connection.open_artifact(header).await?;
            writer.write_all(&bytes).await?;
            return writer.finish().await;
        }
        let id: String = self
            .output_db
            .lock()
            .await
            .connection()
            .query_row(
                "SELECT ref_id FROM outputs WHERE sha256=?1 AND byte_len=?2 LIMIT 1",
                rusqlite::params![
                    header.sha256,
                    i64::try_from(header.byte_len).map_err(io::Error::other)?
                ],
                |row| row.get(0),
            )
            .optional()
            .map_err(io::Error::other)?
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "committed artifact missing"))?;
        let id: OutputRefId = id.parse().map_err(io::Error::other)?;
        let mut writer = self.connection.open_artifact(header).await?;
        let mut offset = 0;
        while offset < header.byte_len {
            let count = usize::try_from((header.byte_len - offset).min(64 * 1024))
                .map_err(io::Error::other)?;
            let bytes = self
                .outputs
                .lock()
                .await
                .read_range(id, offset, count)
                .map_err(io::Error::other)?;
            if bytes.is_empty() {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "committed artifact truncated",
                ));
            }
            offset += u64::try_from(bytes.len()).map_err(io::Error::other)?;
            writer.write_all(&bytes).await?;
        }
        writer.finish().await
    }
}

impl SubOutboxTransport for MeshSubOutboxTransport {
    fn escalate<'a>(&'a self, entry: &'a Entry) -> BoxFuture<'a, io::Result<EscalateResult>> {
        Box::pin(async move {
            let params: EscalateParams =
                serde_json::from_str(&entry.payload_json).map_err(io::Error::other)?;
            let reply = self
                .connection
                .request(
                    WireMethod::DroneEscalate,
                    serde_json::to_value(params).map_err(io::Error::other)?,
                )
                .await?;
            serde_json::from_value(reply).map_err(io::Error::other)
        })
    }
    fn result<'a>(&'a self, entry: &'a Entry) -> BoxFuture<'a, io::Result<ResultAck>> {
        Box::pin(async move {
            let params: ResultParams =
                serde_json::from_str(&entry.payload_json).map_err(io::Error::other)?;
            self.send_artifact(&params.output).await?;
            if let Some(patch) = &params.patch {
                self.send_artifact(patch).await?;
            }
            let reply = self
                .connection
                .request(
                    WireMethod::DroneResult,
                    serde_json::to_value(params).map_err(io::Error::other)?,
                )
                .await?;
            serde_json::from_value(reply).map_err(io::Error::other)
        })
    }
}
