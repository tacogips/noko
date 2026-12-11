//! Tracks permission replies through the client transport.
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex},
    time::Duration,
};

use noko_acp::{
    client::ClientHandler,
    transport::{Transport, TransportDecorator, TransportFuture},
    wire::{AcpError, ErrorCode},
};
use noko_redact::{Redactor, StreamingRedactor};
use serde_json::{Value, json};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

/// Permission callback lifetime, independent of a turn's cancellation token.
pub struct PermissionLifetime {
    cancel: CancellationToken,
    pending: Mutex<HashSet<String>>,
    changed: Notify,
    #[cfg(test)]
    pub trace: Mutex<Option<Arc<Mutex<Vec<Value>>>>>,
}

impl PermissionLifetime {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancel: CancellationToken::new(),
            pending: Mutex::new(HashSet::new()),
            changed: Notify::new(),
            #[cfg(test)]
            trace: Mutex::new(None),
        })
    }

    pub fn cancel(&self) {
        self.cancel.cancel();
    }

    /// Waits for response writes, not merely callback completion.
    pub async fn wait_for_replies(&self, timeout: Duration) -> bool {
        tokio::time::timeout(timeout, async {
            loop {
                let notified = self.changed.notified();
                if self
                    .pending
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .is_empty()
                {
                    break;
                }
                notified.await;
            }
        })
        .await
        .is_ok()
    }
}

pub struct PermissionTransportDecorator(pub Arc<PermissionLifetime>);
impl TransportDecorator for PermissionTransportDecorator {
    fn wrap_client_transport(&self, transport: Arc<dyn Transport>) -> Arc<dyn Transport> {
        Arc::new(TrackedTransport {
            inner: transport,
            lifetime: self.0.clone(),
        })
    }
}

struct TrackedTransport {
    inner: Arc<dyn Transport>,
    lifetime: Arc<PermissionLifetime>,
}
impl Transport for TrackedTransport {
    fn read_line(&self) -> TransportFuture<'_, Option<Vec<u8>>> {
        Box::pin(async move {
            let line = self.inner.read_line().await?;
            if let Some(value) = line
                .as_deref()
                .and_then(|v| serde_json::from_slice::<Value>(v).ok())
                && matches!(
                    value.get("method").and_then(Value::as_str),
                    Some("session/request_permission" | "session/request_question")
                )
                && let Some(id) = value.get("id")
            {
                self.lifetime
                    .pending
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .insert(id.to_string());
            }
            #[cfg(test)]
            if let Some(value) = line
                .as_deref()
                .and_then(|v| serde_json::from_slice::<Value>(v).ok())
                && let Some(trace) = self.lifetime.trace.lock().unwrap().as_ref()
            {
                trace
                    .lock()
                    .unwrap()
                    .push(json!({"event":"read", "message":value}));
            }
            Ok(line)
        })
    }
    fn write_line<'a>(&'a self, line: &'a [u8]) -> TransportFuture<'a, ()> {
        Box::pin(async move {
            self.inner.write_line(line).await?;
            #[cfg(test)]
            if let Ok(value) = serde_json::from_slice::<Value>(line)
                && let Some(trace) = self.lifetime.trace.lock().unwrap().as_ref()
            {
                trace
                    .lock()
                    .unwrap()
                    .push(json!({"event":"write", "message":value}));
            }
            if let Ok(value) = serde_json::from_slice::<Value>(line)
                && value.get("method").is_none()
                && let Some(id) = value.get("id")
            {
                self.lifetime
                    .pending
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .remove(&id.to_string());
                self.lifetime.changed.notify_one();
            }
            Ok(())
        })
    }
    fn close(&self) -> TransportFuture<'_, ()> {
        self.inner.close()
    }
}

struct StreamEntry {
    stream: StreamingRedactor,
    template: Value,
    v2: bool,
}

pub struct PermissionHandler {
    inner: Arc<dyn ClientHandler>,
    lifetime: Arc<PermissionLifetime>,
    redactor: Redactor,
    streams: tokio::sync::Mutex<HashMap<(String, String), StreamEntry>>,
}
impl PermissionHandler {
    pub fn new(
        inner: Arc<dyn ClientHandler>,
        lifetime: Arc<PermissionLifetime>,
        redactor: Redactor,
    ) -> Self {
        Self {
            inner,
            lifetime,
            redactor,
            streams: tokio::sync::Mutex::new(HashMap::new()),
        }
    }

    async fn update(&self, update: &Value, v2: bool) {
        let body = update.get("update").unwrap_or(update);
        let kind = body.get("sessionUpdate").and_then(Value::as_str);
        if matches!(kind, Some("agent_message_chunk" | "agent_thought_chunk"))
            && let Some(text) = body.pointer("/content/text").and_then(Value::as_str)
        {
            let key = (
                kind.unwrap_or_default().to_owned(),
                body.get("messageId")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_owned(),
            );
            let mut streams = self.streams.lock().await;
            if !streams.contains_key(&key) && streams.len() >= 32 {
                return;
            }
            let entry = streams.entry(key).or_insert_with(|| StreamEntry {
                stream: self.redactor.stream(),
                template: update.clone(),
                v2,
            });
            let safe = entry.stream.push(text);
            if !safe.is_empty() {
                let mut value = update.clone();
                if value.get("update").is_some() {
                    value["update"]["content"]["text"] = Value::String(safe);
                } else {
                    value["content"]["text"] = Value::String(safe);
                }
                drop(streams);
                let value = redact_keys(&self.redactor, self.redactor.redact_json(&value));
                if v2 {
                    self.inner.on_session_update_v2(&value).await;
                } else {
                    self.inner.on_session_update_v1(&value).await;
                }
            }
        } else {
            let value = redact_keys(&self.redactor, self.redactor.redact_json(update));
            if v2 {
                self.inner.on_session_update_v2(&value).await;
            } else {
                self.inner.on_session_update_v1(&value).await;
            }
        }
    }

    pub async fn finish(&self, success: bool) {
        let entries: Vec<_> = self
            .streams
            .lock()
            .await
            .drain()
            .map(|(_, entry)| entry)
            .collect();
        for entry in entries {
            if success {
                let safe = entry.stream.finish();
                if !safe.is_empty() {
                    let mut value = entry.template;
                    if value.get("update").is_some() {
                        value["update"]["content"]["text"] = Value::String(safe);
                    } else {
                        value["content"]["text"] = Value::String(safe);
                    }
                    let value = redact_keys(&self.redactor, self.redactor.redact_json(&value));
                    if entry.v2 {
                        self.inner.on_session_update_v2(&value).await;
                    } else {
                        self.inner.on_session_update_v1(&value).await;
                    }
                }
            } else {
                entry.stream.cancel();
            }
        }
    }
}
impl ClientHandler for PermissionHandler {
    fn on_session_update_v1<'a>(
        &'a self,
        update: &'a Value,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(self.update(update, false))
    }
    fn on_session_update_v2<'a>(
        &'a self,
        update: &'a Value,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(self.update(update, true))
    }
    fn handle_request<'a>(
        &'a self,
        cancel: CancellationToken,
        method: &'a str,
        params: Value,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Value, AcpError>> + Send + 'a>>
    {
        Box::pin(async move {
            if method != "session/request_permission" && method != "session/request_question" {
                return Err(AcpError::new(
                    ErrorCode::MethodNotFound,
                    "unsupported request",
                ));
            }
            let mut params = params;
            if let Some(title) = params.pointer_mut("/toolCall/title")
                && let Some(text) = title.as_str()
            {
                *title = Value::String(self.redactor.redact_str(text));
            }
            if let Some(prompt) = params.get_mut("prompt")
                && let Some(text) = prompt.as_str()
            {
                *prompt = Value::String(self.redactor.redact_str(text));
            }
            tokio::select! {
                () = self.lifetime.cancel.cancelled() => Ok(json!({"outcome":{"outcome":"cancelled"}})),
                result = self.inner.handle_request(cancel, method, params) => result,
            }
        })
    }
}

fn redact_keys(redactor: &Redactor, value: Value) -> Value {
    match value {
        Value::Array(items) => Value::Array(
            items
                .into_iter()
                .map(|item| redact_keys(redactor, item))
                .collect(),
        ),
        Value::Object(fields) => Value::Object(
            fields
                .into_iter()
                .map(|(key, value)| (redactor.redact_str(&key), redact_keys(redactor, value)))
                .collect(),
        ),
        other => other,
    }
}
