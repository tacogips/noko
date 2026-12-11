//! Per-session progress routing for dynamically accepted Main connections.
use crate::{
    delegate_sub::SubProgress,
    identity::BoxFuture,
    rpc::{ProgressNotification, WireMethod},
    transport::MeshConnection,
};
use std::{collections::BTreeMap, io, sync::Arc};
use tokio::sync::RwLock;

#[derive(Default)]
pub(super) struct SessionProgress {
    pub(super) peers: RwLock<BTreeMap<String, (uuid::Uuid, MeshConnection)>>,
    pub fallback: Option<Arc<dyn SubProgress>>,
}
impl SessionProgress {
    pub async fn bind(&self, peer: &str, id: uuid::Uuid, connection: MeshConnection) {
        self.peers
            .write()
            .await
            .insert(peer.to_owned(), (id, connection));
    }
    pub async fn unbind(&self, peer: &str, id: uuid::Uuid) {
        let mut peers = self.peers.write().await;
        if peers.get(peer).is_some_and(|(current, _)| *current == id) {
            peers.remove(peer);
        }
    }
    pub async fn is_current(&self, peer: &str, id: uuid::Uuid) -> bool {
        self.peers
            .read()
            .await
            .get(peer)
            .is_some_and(|(current, _)| *current == id)
    }
}
impl SubProgress for SessionProgress {
    fn notify<'a>(&'a self, progress: ProgressNotification) -> BoxFuture<'a, io::Result<()>> {
        Box::pin(async move {
            let task: crate::ids::MeshTaskId =
                progress.task_id.parse().map_err(io::Error::other)?;
            let connection = self
                .peers
                .read()
                .await
                .get(&task.origin.to_string())
                .map(|(_, connection)| connection.clone());
            if let Some(connection) = connection {
                connection
                    .notify(
                        WireMethod::DroneProgress,
                        serde_json::to_value(progress).map_err(io::Error::other)?,
                    )
                    .await
            } else if let Some(fallback) = &self.fallback {
                fallback.notify(progress).await
            } else {
                Err(io::Error::new(
                    io::ErrorKind::NotConnected,
                    "Main session unavailable",
                ))
            }
        })
    }
}
