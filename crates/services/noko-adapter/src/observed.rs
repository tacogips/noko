//! Forward already-redacted ACP updates through the monitored receipt boundary.
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicU64, Ordering},
};

use noko_acp::{client::ClientHandler, wire::AcpError};
use noko_ai_agents::executor::BoxFuture;
use noko_runner::{
    dispatch::{AttemptEventSink, ObservedBackendEvent},
    library_events::Interaction,
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

pub(crate) struct ObservedHandler {
    pub inner: Arc<dyn ClientHandler>,
    pub events: Arc<dyn AttemptEventSink>,
    pub event: Arc<dyn Fn(Value) -> ObservedBackendEvent + Send + Sync>,
    pub failed: CancellationToken,
    pub permission_denied: Arc<AtomicBool>,
}

impl ClientHandler for ObservedHandler {
    fn on_session_update_v1<'a>(&'a self, update: &'a Value) -> BoxFuture<'a, ()> {
        Box::pin(async move {
            if update
                .pointer("/update/sessionUpdate")
                .or_else(|| update.get("sessionUpdate"))
                .and_then(Value::as_str)
                == Some("permission_denied")
            {
                self.permission_denied.store(true, Ordering::Release);
            }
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
            if update
                .pointer("/update/sessionUpdate")
                .or_else(|| update.get("sessionUpdate"))
                .and_then(Value::as_str)
                == Some("permission_denied")
            {
                self.permission_denied.store(true, Ordering::Release);
            }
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
        Box::pin(async move {
            static NEXT_REQUEST: AtomicU64 = AtomicU64::new(1);
            let interaction = match method {
                "session/request_permission" => {
                    let options = params
                        .get("options")
                        .and_then(Value::as_array)
                        .map(|options| {
                            options
                                .iter()
                                .filter_map(|o| {
                                    o.get("optionId").and_then(Value::as_str).map(str::to_owned)
                                })
                                .collect()
                        })
                        .unwrap_or_default();
                    let action = params
                        .pointer("/toolCall/title")
                        .and_then(Value::as_str)
                        .unwrap_or("Permission requested")
                        .to_owned();
                    Interaction::Permission { action, options }
                }
                "session/request_question" => {
                    let prompt = params
                        .get("prompt")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_owned();
                    let options = params
                        .get("options")
                        .and_then(Value::as_array)
                        .map(|options| {
                            options
                                .iter()
                                .filter_map(Value::as_str)
                                .map(str::to_owned)
                                .collect()
                        })
                        .unwrap_or_default();
                    Interaction::Question { prompt, options }
                }
                _ => return self.inner.handle_request(cancel, method, params).await,
            };
            let id = format!("request-{}", NEXT_REQUEST.fetch_add(1, Ordering::Relaxed));
            let answer = tokio::select! {
                () = cancel.cancelled() => None,
                result = self.events.request(id, interaction) => result.ok(),
            };
            match (method, answer) {
                ("session/request_permission", Some(value)) => {
                    let option = value
                        .as_str()
                        .or_else(|| value.get("OptionId").and_then(Value::as_str));
                    match option {
                        Some(id) => Ok(json!({"outcome":{"outcome":"selected", "optionId":id}})),
                        None => Ok(json!({"outcome":{"outcome":"cancelled"}})),
                    }
                }
                ("session/request_permission", _) => Ok(json!({"outcome":{"outcome":"cancelled"}})),
                (_, Some(value)) => Ok(json!({"answer":value})),
                _ => Err(AcpError::new(
                    noko_acp::wire::ErrorCode::InternalError,
                    "interaction unavailable",
                )),
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_runner::library_events::{LibraryEvent, LibraryEvents};
    use noko_session::{AdapterError, AdapterFuture, SessionId};

    struct Sink(LibraryEvents);
    impl AttemptEventSink for Sink {
        fn on_event(&self, _: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
            Box::pin(async { Ok(()) })
        }
        fn request<'a>(&'a self, id: String, interaction: Interaction) -> AdapterFuture<'a, Value> {
            Box::pin(async move {
                self.0
                    .request(id, interaction)
                    .await
                    .map_err(|e| AdapterError(e.to_string()))
            })
        }
    }

    #[tokio::test]
    async fn question_callback_delivers_free_text_answer() {
        let bridge = LibraryEvents::new(SessionId::new("session").unwrap(), 8);
        let mut events = bridge.subscribe();
        let handler = ObservedHandler {
            inner: Arc::new(crate::agent_routes::DenyPermissionClient),
            events: Arc::new(Sink(bridge.clone())),
            event: Arc::new(|_| unreachable!()),
            failed: CancellationToken::new(),
            permission_denied: Arc::new(AtomicBool::new(false)),
        };
        let request = handler.handle_request(
            CancellationToken::new(),
            "session/request_question",
            json!({"prompt":"What next?", "options": []}),
        );
        tokio::pin!(request);
        let id = tokio::select! {
            result = &mut request => panic!("completed before answer: {result:?}"),
            event = events.recv() => match event.unwrap() {
                LibraryEvent::Question { request_id, interaction: Interaction::Question { prompt, options }, .. } => {
                    assert_eq!(prompt, "What next?");
                    assert!(options.is_empty());
                    request_id
                }
                other => panic!("unexpected event: {other:?}"),
            }
        };
        bridge.answer(&id, json!("free text")).unwrap();
        assert_eq!(request.await.unwrap(), json!({"answer":"free text"}));
    }
}
