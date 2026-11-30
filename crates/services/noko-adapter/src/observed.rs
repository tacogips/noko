//! Forward already-redacted ACP updates through the monitored receipt boundary.
use std::sync::Arc;

use noko_acp::{client::ClientHandler, wire::AcpError};
use noko_ai_agents::executor::BoxFuture;
use noko_runner::dispatch::{AttemptEventSink, ObservedBackendEvent};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

pub(crate) struct ObservedHandler {
    pub inner: Arc<dyn ClientHandler>,
    pub events: Arc<dyn AttemptEventSink>,
    pub event: Arc<dyn Fn(Value) -> ObservedBackendEvent + Send + Sync>,
    pub failed: CancellationToken,
}

impl ClientHandler for ObservedHandler {
    fn on_session_update_v1<'a>(&'a self, update: &'a Value) -> BoxFuture<'a, ()> {
        Box::pin(async move {
            if self
                .events
                .on_event((self.event)(update.clone()))
                .await
                .is_err()
            {
                self.failed.cancel();
                return;
            }
            self.inner.on_session_update_v1(update).await;
        })
    }
    fn on_session_update_v2<'a>(&'a self, update: &'a Value) -> BoxFuture<'a, ()> {
        Box::pin(async move {
            if self
                .events
                .on_event((self.event)(update.clone()))
                .await
                .is_err()
            {
                self.failed.cancel();
                return;
            }
            self.inner.on_session_update_v2(update).await;
        })
    }
    fn handle_request<'a>(
        &'a self,
        cancel: CancellationToken,
        method: &'a str,
        params: Value,
    ) -> BoxFuture<'a, Result<Value, AcpError>> {
        self.inner.handle_request(cancel, method, params)
    }
}
