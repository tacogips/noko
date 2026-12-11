use noko_runner::dispatch::{BackendEventReceipt, ObservedBackendEvent};
use noko_session::{AdapterError, AdapterFuture, ExecutionId, SessionId};
use noko_store_sqlite::{SqliteStore, backend_events::append_backend_event_in};
use serde_json::json;
use std::sync::Arc;

/// Durable, bounded receipt storage for attempt-scoped backend events.
pub struct SqliteBackendEventReceipt {
    store: Arc<SqliteStore>,
    keep: usize,
}
impl SqliteBackendEventReceipt {
    pub fn new(store: Arc<SqliteStore>) -> Self {
        Self { store, keep: 20 }
    }
}
impl BackendEventReceipt for SqliteBackendEventReceipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async {
            Err(AdapterError(
                "backend event receipt requires attempt identity".into(),
            ))
        })
    }
    fn persist_attempt<'a>(
        &'a self,
        session: &'a SessionId,
        execution: &'a ExecutionId,
        event: &'a ObservedBackendEvent,
    ) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            if event.is_heartbeat {
                return Ok(());
            }
            let mut receipt = json!({"kind": event.kind, "isHeartbeat": event.is_heartbeat, "backendSessionId": event.backend_session_id, "observedAt": event.observed_at.to_rfc3339(), "deltaBytes": event.streamed_text_delta.as_ref().map_or(0, String::len)});
            if event.kind == "permission_denied" {
                let update = event.payload.get("update").unwrap_or(&event.payload);
                if let Some(name) = update.get("toolName").and_then(serde_json::Value::as_str)
                    && matches!(
                        name,
                        "read"
                            | "edit"
                            | "delete"
                            | "move"
                            | "search"
                            | "execute"
                            | "think"
                            | "fetch"
                            | "switch_mode"
                            | "other"
                            | "unknown"
                    )
                {
                    receipt["toolName"] = json!(name);
                }
                if let Some(id) = update.get("requestId")
                    && (id.is_i64() || id.as_str().is_some_and(|id| id.len() <= 128))
                {
                    receipt["requestId"] = id.clone();
                }
            }
            let json = receipt.to_string();
            let store = self.store.clone();
            let session = session.clone();
            let execution = execution.clone();
            let keep = self.keep;
            tokio::task::spawn_blocking(move || {
                store.immediate_transaction(|tx| {
                    append_backend_event_in(tx, &session, &execution, &json, keep)
                })
            })
            .await
            .map_err(|_| AdapterError("backend event receipt failed".into()))?
            .map_err(|_| AdapterError("backend event receipt failed".into()))?;
            Ok(())
        })
    }
}
