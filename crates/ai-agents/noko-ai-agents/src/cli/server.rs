use super::{CliIo, client::config};
use crate::{
    agent::Agent,
    core::{EnvMap, PermissionMode, Vendor},
    executor::Executor,
};
use noko_acp::{
    server::{AgentConn, Server},
    transport::{StreamTransport, Transport, TransportFuture},
    wire::Dialect,
};
use noko_clock::Clock;
use std::{sync::Arc, time::Duration};
use tokio::io::AsyncWriteExt;
use tokio_util::sync::CancellationToken;

struct Monitored {
    inner: Arc<dyn Transport>,
    eof: CancellationToken,
}
impl Transport for Monitored {
    fn read_line(&self) -> TransportFuture<'_, Option<Vec<u8>>> {
        Box::pin(async move {
            let result = self.inner.read_line().await;
            if !matches!(result, Ok(Some(_))) {
                self.eof.cancel();
            }
            result
        })
    }
    fn write_line<'a>(&'a self, line: &'a [u8]) -> TransportFuture<'a, ()> {
        self.inner.write_line(line)
    }
    fn close(&self) -> TransportFuture<'_, ()> {
        self.inner.close()
    }
}

pub(super) async fn run(
    env: EnvMap,
    mut io: CliIo,
    cancel: CancellationToken,
    executor: Arc<dyn Executor>,
    clock: Arc<dyn Clock>,
    vendor: Vendor,
) -> i32 {
    let agent = Agent::new(executor, clock, config(vendor, env, PermissionMode::None));
    let server = Arc::new(Server::new(Some(agent.clone()), Some(agent.clone())));
    let eof = CancellationToken::new();
    let transport = Arc::new(Monitored {
        inner: Arc::new(StreamTransport::new(io.stdin, io.stdout, 64 * 1024 * 1024)),
        eof: eof.clone(),
    });
    let conn = AgentConn::new(transport, Dialect::acp(), server, None);
    agent.attach_conn(conn.conn.clone());
    tokio::select! { ()=cancel.cancelled()=>{}, ()=eof.cancelled()=>{} }
    let result = tokio::time::timeout(Duration::from_secs(10), async {
        let result = agent.close().await;
        conn.conn.close().await;
        result
    })
    .await;
    match result {
        Ok(Ok(())) => 0,
        Ok(Err(error)) => {
            let _ = io.stderr.write_all(format!("{error}\n").as_bytes()).await;
            1
        }
        Err(_) => {
            let _ = io.stderr.write_all(b"server close timed out\n").await;
            1
        }
    }
}
