//! In-process client and server pairing.

use std::sync::Arc;

use crate::{
    client::{Client, ClientHandler},
    server::{AgentConn, Server},
    transport::{Transport, TransportDecorator, new_memory_pipe},
    wire::Dialect,
};

/// A client and server connected through an in-memory transport.
pub struct InProcess {
    pub client: Client,
    pub agent: AgentConn,
}

impl InProcess {
    #[must_use]
    pub fn new(
        server: Arc<Server>,
        handler: Arc<dyn ClientHandler>,
        capacity: usize,
        decorator: Option<&dyn TransportDecorator>,
    ) -> Self {
        let (client_transport, server_transport) = new_memory_pipe(capacity);
        let transport: Arc<dyn Transport> = Arc::new(client_transport);
        let transport = match decorator {
            Some(decorator) => decorator.wrap_client_transport(transport),
            None => transport,
        };
        let client = Client::new(transport, handler);
        let agent = AgentConn::new(Arc::new(server_transport), Dialect::acp(), server, None);
        Self { client, agent }
    }

    pub async fn close(&self) {
        self.client.close().await;
        self.agent.conn.close().await;
    }
}
