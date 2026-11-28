use std::sync::Arc;

use noko_acp::{
    client::ClientHandler,
    conn::Disposition,
    in_process::InProcess,
    server::{AgentFuture, Server, V1Agent, V2Agent},
    wire::AcpError,
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

struct Handler;
impl ClientHandler for Handler {}

struct Agent;
impl V1Agent for Agent {
    fn initialize(&self, _: Value) -> AgentFuture<'_, Result<Value, AcpError>> {
        Box::pin(async { Ok(json!({"agentCapabilities": {}})) })
    }

    fn request<'a>(
        &'a self,
        _: CancellationToken,
        method: &'a str,
        _: Value,
    ) -> AgentFuture<'a, Result<Value, AcpError>> {
        Box::pin(async move { Ok(json!({"version": 1, "method": method})) })
    }
}
impl V2Agent for Agent {
    fn initialize(&self, _: Value) -> AgentFuture<'_, Result<Value, AcpError>> {
        Box::pin(async { Ok(json!({"agentCapabilities": {}})) })
    }

    fn request<'a>(
        &'a self,
        _: CancellationToken,
        method: &'a str,
        _: Value,
    ) -> AgentFuture<'a, Result<Value, AcpError>> {
        Box::pin(async move { Ok(json!({"version": 2, "method": method})) })
    }

    fn admit_prompt<'a>(&'a self, _: CancellationToken, _: Value) -> AgentFuture<'a, Disposition> {
        Box::pin(async { Disposition::Respond(json!({"messageId": "message-1"})) })
    }
}

#[tokio::test]
async fn v2_negotiation_and_version_routing() {
    let server = Arc::new(Server::new(Some(Arc::new(Agent)), Some(Arc::new(Agent))));
    let pair = InProcess::new(server, Arc::new(Handler), 8, None);
    let cancel = CancellationToken::new();
    let response = pair
        .client
        .negotiate(
            &cancel,
            json!({"protocolVersion": 2}),
            Some(json!({"protocolVersion": 1})),
        )
        .await
        .unwrap();
    assert_eq!(response["protocolVersion"], 2);
    assert_eq!(pair.client.version(), Some(2));
    let conn = pair.client.connection();
    assert_eq!(
        conn.call(&cancel, "session/new", json!({"cwd": "relative"}))
            .await
            .unwrap_err()
            .code,
        -32602
    );
    let created = conn
        .call(&cancel, "session/new", json!({"cwd": "/tmp"}))
        .await
        .unwrap();
    assert_eq!(created["version"], 2);
    assert_eq!(
        conn.call(&cancel, "session/prompt", json!({}))
            .await
            .unwrap()["messageId"],
        "message-1"
    );
    assert_eq!(
        conn.call(&cancel, "authenticate", json!({}))
            .await
            .unwrap_err()
            .code,
        -32601
    );
    assert_eq!(
        conn.call(&cancel, "initialize", json!({"protocolVersion": 2}))
            .await
            .unwrap_err()
            .code,
        -32600
    );
    pair.close().await;
}

#[tokio::test]
async fn v1_fallback_and_version_routing() {
    let server = Arc::new(Server::new(Some(Arc::new(Agent)), None));
    let pair = InProcess::new(server, Arc::new(Handler), 8, None);
    let cancel = CancellationToken::new();
    let response = pair
        .client
        .negotiate(
            &cancel,
            json!({"protocolVersion": 2}),
            Some(json!({"protocolVersion": 1})),
        )
        .await
        .unwrap();
    assert_eq!(response["protocolVersion"], 1);
    assert_eq!(pair.client.version(), Some(1));
    let conn = pair.client.connection();
    assert_eq!(
        conn.call(&cancel, "session/set_model", json!({"modelId": "example"}))
            .await
            .unwrap()["version"],
        1
    );
    assert_eq!(
        conn.call(&cancel, "auth/login", json!({}))
            .await
            .unwrap_err()
            .code,
        -32601
    );
    pair.close().await;
}
