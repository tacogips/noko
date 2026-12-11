//! Client notification and turn-tracking primitives.

use std::{
    collections::HashMap,
    future::Future,
    ops::{Deref, DerefMut},
    pin::Pin,
    sync::{
        Arc, Mutex as SyncMutex, MutexGuard, PoisonError, Weak,
        atomic::{AtomicBool, AtomicU16, Ordering},
    },
};

use serde_json::Value;
use tokio::sync::{Mutex, mpsc, mpsc::error::TrySendError};
use tokio_util::sync::CancellationToken;

use crate::{
    conn::{AdmissionFuture, Conn, ConnHandler, Disposition, HandlerError, NotificationFuture},
    patch::Patch,
    transport::Transport,
    types::{
        shared::{
            PermissionOption, PermissionOutcome, RequestPermissionResponse,
            validate_permission_choice,
        },
        v1, v2,
    },
    wire::{AcpError, Dialect, ErrorCode, RequestId},
};

type HandlerFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Handles agent requests and observes session updates in wire order.
pub trait ClientHandler: Send + Sync {
    fn on_session_update_v1<'a>(&'a self, _update: &'a Value) -> HandlerFuture<'a, ()> {
        Box::pin(async {})
    }

    fn on_session_update_v2<'a>(&'a self, _update: &'a Value) -> HandlerFuture<'a, ()> {
        Box::pin(async {})
    }

    fn handle_request<'a>(
        &'a self,
        _cancel: CancellationToken,
        method: &'a str,
        _params: Value,
    ) -> HandlerFuture<'a, Result<Value, AcpError>> {
        Box::pin(async move {
            Err(AcpError::new(
                ErrorCode::MethodNotFound,
                format!("method not found: {method}"),
            ))
        })
    }
}

/// Protocol version used to dispatch an update.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UpdateVersion {
    V1,
    V2,
}

/// Updates one subscriber may leave unread before it is disconnected.
pub const UPDATE_QUEUE_CAPACITY: usize = 8192;

#[derive(Debug)]
struct Subscriber {
    sender: mpsc::Sender<Value>,
    lagged: Arc<AtomicBool>,
}

impl Subscriber {
    /// Queue an update without waiting; returns whether to keep the subscriber.
    ///
    /// Publishing runs on the connection ingress task, which also delivers call
    /// responses, so waiting here could deadlock a caller that reads updates
    /// only after its call returns. Skipping one update would leave a silent
    /// gap, so a full subscriber is disconnected instead.
    fn offer(&self, update: &Value) -> bool {
        match self.sender.try_send(update.clone()) {
            Ok(()) => true,
            Err(TrySendError::Full(_)) => {
                self.lagged.store(true, Ordering::Release);
                false
            }
            Err(TrySendError::Closed(_)) => false,
        }
    }
}

type Subscribers = HashMap<String, Vec<Subscriber>>;

/// Never held across an await, and never while another lock is acquired.
fn lock_subscribers(subscribers: &SyncMutex<Subscribers>) -> MutexGuard<'_, Subscribers> {
    subscribers.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Drop closed senders for one session, and the session entry once it is empty.
fn retain_session(
    subscribers: &mut Subscribers,
    session_id: &str,
    keep: impl FnMut(&Subscriber) -> bool,
) {
    if let Some(senders) = subscribers.get_mut(session_id) {
        senders.retain(keep);
        if senders.is_empty() {
            subscribers.remove(session_id);
        }
    }
}

/// Updates for one subscribed session; dropping it unregisters the subscription.
///
/// Dereferences to the underlying channel receiver. The stream ends early if
/// more than [`UPDATE_QUEUE_CAPACITY`] updates go unread; see
/// [`UpdateReceiver::lagged`].
#[derive(Debug)]
pub struct UpdateReceiver {
    receiver: mpsc::Receiver<Value>,
    lagged: Arc<AtomicBool>,
    session_id: String,
    // Weak, so a live receiver does not keep the senders of a dropped hub open.
    subscribers: Weak<SyncMutex<Subscribers>>,
}

impl UpdateReceiver {
    /// Whether this subscription was disconnected for reading too slowly.
    ///
    /// Updates queued before the disconnect remain readable.
    #[must_use]
    pub fn lagged(&self) -> bool {
        self.lagged.load(Ordering::Acquire)
    }
}

impl Deref for UpdateReceiver {
    type Target = mpsc::Receiver<Value>;

    fn deref(&self) -> &Self::Target {
        &self.receiver
    }
}

impl DerefMut for UpdateReceiver {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.receiver
    }
}

impl Drop for UpdateReceiver {
    fn drop(&mut self) {
        // Closing first marks our own sender as removable.
        self.receiver.close();
        if let Some(subscribers) = self.subscribers.upgrade() {
            retain_session(
                &mut lock_subscribers(&subscribers),
                &self.session_id,
                |subscriber| !subscriber.sender.is_closed(),
            );
        }
    }
}

/// Delivers the global handler before subscribers for each session update.
pub struct UpdateHub {
    handler: Arc<dyn ClientHandler>,
    subscribers: Arc<SyncMutex<Subscribers>>,
    dispatch: Mutex<()>,
}

impl UpdateHub {
    #[must_use]
    pub fn new(handler: Arc<dyn ClientHandler>) -> Self {
        Self {
            handler,
            subscribers: Arc::default(),
            dispatch: Mutex::new(()),
        }
    }

    pub async fn subscribe(&self, session_id: impl Into<String>) -> UpdateReceiver {
        let session_id = session_id.into();
        let (sender, receiver) = mpsc::channel(UPDATE_QUEUE_CAPACITY);
        let lagged = Arc::new(AtomicBool::new(false));
        lock_subscribers(&self.subscribers)
            .entry(session_id.clone())
            .or_default()
            .push(Subscriber {
                sender,
                lagged: Arc::clone(&lagged),
            });
        UpdateReceiver {
            receiver,
            lagged,
            session_id,
            subscribers: Arc::downgrade(&self.subscribers),
        }
    }

    /// Call from the connection ingress loop in wire arrival order.
    pub async fn publish(&self, version: UpdateVersion, session_id: &str, update: Value) {
        let _dispatch = self.dispatch.lock().await;
        match version {
            UpdateVersion::V1 => self.handler.on_session_update_v1(&update).await,
            UpdateVersion::V2 => self.handler.on_session_update_v2(&update).await,
        }
        retain_session(
            &mut lock_subscribers(&self.subscribers),
            session_id,
            |subscriber| subscriber.offer(&update),
        );
    }
}

struct ClientIngress {
    handler: Arc<dyn ClientHandler>,
    hub: Arc<UpdateHub>,
    version: AtomicU16,
    read_text: AtomicBool,
    write_text: AtomicBool,
    elicitation: AtomicBool,
}

impl ConnHandler for ClientIngress {
    fn on_request<'a>(
        &'a self,
        _id: &'a RequestId,
        method: &'a str,
        params: Value,
        cancel: CancellationToken,
    ) -> AdmissionFuture<'a> {
        let version = self.version.load(Ordering::Acquire);
        let permitted = match method {
            "session/request_permission" | "session/request_question" => {
                version == 1 || version == 2
            }
            "fs/read_text_file" => version == 1 && self.read_text.load(Ordering::Acquire),
            "fs/write_text_file" => version == 1 && self.write_text.load(Ordering::Acquire),
            "elicitation/create" => version == 2 && self.elicitation.load(Ordering::Acquire),
            name if name.starts_with('_') => version == 1 || version == 2,
            _ => false,
        };
        if !permitted {
            return Box::pin(async { Disposition::Unhandled });
        }
        let handler = Arc::clone(&self.handler);
        let method = method.to_owned();
        Box::pin(async move {
            Disposition::Run(Box::pin(async move {
                let offered = if method == "session/request_permission" {
                    params.get("options").and_then(|v| {
                        serde_json::from_value::<Vec<PermissionOption>>(v.clone()).ok()
                    })
                } else {
                    None
                };
                let result = handler
                    .handle_request(cancel, &method, params)
                    .await
                    .map_err(HandlerError::Protocol)?;
                if method != "session/request_permission" {
                    return Ok(result);
                }
                let outcome = serde_json::from_value::<RequestPermissionResponse>(result)
                    .map(|r| r.outcome)
                    .unwrap_or(PermissionOutcome::Cancelled);
                let outcome =
                    validate_permission_choice(offered.as_deref().unwrap_or(&[]), outcome);
                serde_json::to_value(RequestPermissionResponse { outcome })
                    .map_err(|error| HandlerError::Internal(error.to_string()))
            }))
        })
    }

    fn on_notify<'a>(&'a self, method: &'a str, params: Value) -> NotificationFuture<'a> {
        Box::pin(async move {
            if method == "elicitation/complete"
                && self.version.load(Ordering::Acquire) == 2
                && self.elicitation.load(Ordering::Acquire)
            {
                let _ = self
                    .handler
                    .handle_request(CancellationToken::new(), method, params)
                    .await;
                return;
            }
            if method != "session/update" {
                return;
            }
            let version = self.version.load(Ordering::Acquire);
            let valid = match version {
                1 => serde_json::from_value::<v1::SessionNotification>(params.clone()).is_ok(),
                2 => serde_json::from_value::<v2::V2SessionNotification>(params.clone()).is_ok(),
                _ => false,
            };
            if valid && let Some(session) = params.get("sessionId").and_then(Value::as_str) {
                self.hub
                    .publish(
                        if version == 1 {
                            UpdateVersion::V1
                        } else {
                            UpdateVersion::V2
                        },
                        session,
                        params.clone(),
                    )
                    .await;
            }
        })
    }
}

/// A client connection with ordered notification dispatch and version negotiation.
pub struct Client {
    conn: Conn,
    ingress: Arc<ClientIngress>,
}

impl Client {
    #[must_use]
    pub fn new(transport: Arc<dyn Transport>, handler: Arc<dyn ClientHandler>) -> Self {
        let hub = Arc::new(UpdateHub::new(Arc::clone(&handler)));
        let ingress = Arc::new(ClientIngress {
            handler,
            hub,
            version: AtomicU16::new(0),
            read_text: AtomicBool::new(false),
            write_text: AtomicBool::new(false),
            elicitation: AtomicBool::new(false),
        });
        let conn = Conn::new(transport, Dialect::acp(), ingress.clone(), None);
        Self { conn, ingress }
    }

    /// Initialize with a v2 request; if v1 is selected, optionally repeat using v1 parameters.
    pub async fn negotiate(
        &self,
        cancel: &CancellationToken,
        v2_request: Value,
        v1_fallback: Option<Value>,
    ) -> Result<Value, AcpError> {
        let response = self
            .conn
            .call(cancel, "initialize", v2_request.clone())
            .await?;
        let version = response
            .get("protocolVersion")
            .and_then(Value::as_u64)
            .and_then(|v| u16::try_from(v).ok());
        let Some(version @ (1 | 2)) = version else {
            return Err(AcpError::new(
                ErrorCode::UnsupportedVersion,
                "unsupported protocol version",
            ));
        };
        let mut selected_request = v2_request;
        let mut selected_response = response;
        if version == 1
            && let Some(fallback) = v1_fallback
            && let Ok(repeated) = self.conn.call(cancel, "initialize", fallback.clone()).await
        {
            if repeated.get("protocolVersion").and_then(Value::as_u64) != Some(1) {
                return Err(AcpError::new(
                    ErrorCode::UnsupportedVersion,
                    "unsupported protocol version",
                ));
            }
            selected_response = repeated;
            selected_request = fallback;
        }
        let capabilities = selected_request.get("clientCapabilities");
        let flag = |path: &[&str]| -> bool {
            capabilities
                .and_then(|root| path.iter().try_fold(root, |v, key| v.get(*key)))
                .and_then(Value::as_bool)
                .unwrap_or(false)
        };
        self.ingress
            .read_text
            .store(flag(&["fs", "readTextFile"]), Ordering::Release);
        self.ingress
            .write_text
            .store(flag(&["fs", "writeTextFile"]), Ordering::Release);
        self.ingress.elicitation.store(
            capabilities
                .and_then(|v| v.get("elicitation"))
                .is_some_and(|v| !v.is_null() && v != &Value::Bool(false)),
            Ordering::Release,
        );
        self.ingress.version.store(version, Ordering::Release);
        Ok(selected_response)
    }

    #[must_use]
    pub fn connection(&self) -> &Conn {
        &self.conn
    }

    #[must_use]
    pub fn updates(&self) -> &Arc<UpdateHub> {
        &self.ingress.hub
    }

    #[must_use]
    pub fn version(&self) -> Option<u16> {
        match self.ingress.version.load(Ordering::Acquire) {
            0 => None,
            version => Some(version),
        }
    }

    pub async fn close(&self) {
        self.conn.close().await;
    }
}

/// Tracks the state updates for a single submitted v2 turn.
#[derive(Debug, Default)]
pub struct V2TurnTracker {
    accepted: bool,
    saw_active: bool,
    final_idle: Option<Value>,
    interrupted: bool,
}

impl V2TurnTracker {
    /// Mark the prompt accepted. Call only after subscribing to updates.
    pub fn accept(&mut self) {
        self.accepted = true;
    }

    /// Observe a state update. Unknown state strings do not alter the tracker.
    pub fn observe(&mut self, state: &str, update: Value) {
        if self.is_finished() || self.interrupted {
            return;
        }
        match state {
            "running" | "requires_action" => {
                self.saw_active = true;
                self.final_idle = None;
            }
            "idle" if self.accepted || self.saw_active => self.final_idle = Some(update),
            _ => {}
        }
    }

    /// Stop accepting updates when a connection closes or the caller cancels.
    pub fn interrupt(&mut self) {
        self.interrupted = true;
    }

    #[must_use]
    pub fn is_finished(&self) -> bool {
        self.accepted && self.final_idle.is_some()
    }

    #[must_use]
    pub fn is_interrupted(&self) -> bool {
        self.interrupted
    }

    #[must_use]
    pub fn final_idle(&self) -> Option<&Value> {
        self.final_idle.as_ref()
    }
}

/// Text collected in first-seen message order.
#[derive(Debug, Default)]
pub struct V2MessageTextAccumulator {
    entries: Vec<(String, String)>,
    indices: HashMap<String, usize>,
}

impl V2MessageTextAccumulator {
    fn text_mut(&mut self, message_id: &str) -> &mut String {
        let index = *self
            .indices
            .entry(message_id.to_owned())
            .or_insert_with(|| {
                let index = self.entries.len();
                self.entries.push((message_id.to_owned(), String::new()));
                index
            });
        &mut self.entries[index].1
    }

    pub fn append_chunk(&mut self, message_id: &str, chunk: &str) {
        self.text_mut(message_id).push_str(chunk);
    }

    pub fn apply_message(&mut self, message_id: &str, patch: Patch<String>) {
        match patch {
            Patch::Unchanged => {}
            Patch::Clear => self.text_mut(message_id).clear(),
            Patch::Set(text) => *self.text_mut(message_id) = text,
        }
    }

    #[must_use]
    pub fn messages(&self) -> &[(String, String)] {
        &self.entries
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex as StdMutex};

    use serde_json::json;

    use super::*;
    use crate::{
        conn::{AdmissionFuture, ConnHandler, Disposition, NotificationFuture},
        transport::new_memory_pipe,
    };

    #[test]
    fn tracker_filters_stale_idle_and_stops_after_completion() {
        let mut tracker = V2TurnTracker::default();
        tracker.observe("idle", json!("stale"));
        assert!(tracker.final_idle().is_none());
        tracker.observe("running", json!({}));
        tracker.observe("idle", json!("first"));
        tracker.observe("requires_action", json!({}));
        assert!(tracker.final_idle().is_none());
        tracker.observe("unknown", json!({}));
        tracker.observe("idle", json!("final"));
        assert!(!tracker.is_finished());
        tracker.accept();
        assert!(tracker.is_finished());
        tracker.observe("idle", json!("later"));
        assert_eq!(tracker.final_idle(), Some(&json!("final")));
    }

    #[test]
    fn accumulator_preserves_order_and_applies_patches() {
        let mut text = V2MessageTextAccumulator::default();
        text.append_chunk("a", "one");
        text.append_chunk("b", "two");
        text.append_chunk("a", " more");
        text.apply_message("a", Patch::Unchanged);
        text.apply_message("b", Patch::Set("new".into()));
        assert_eq!(
            text.messages(),
            &[("a".into(), "one more".into()), ("b".into(), "new".into())]
        );
        text.apply_message("a", Patch::Clear);
        assert_eq!(text.messages()[0].1, "");
    }

    struct Handler(Arc<StdMutex<Vec<&'static str>>>);
    impl ClientHandler for Handler {
        fn on_session_update_v2<'a>(&'a self, _update: &'a Value) -> HandlerFuture<'a, ()> {
            Box::pin(async move { self.0.lock().unwrap().push("handler") })
        }
    }

    #[tokio::test]
    async fn handler_runs_before_subscriber_receives_update() {
        let calls = Arc::new(StdMutex::new(Vec::new()));
        let hub = UpdateHub::new(Arc::new(Handler(Arc::clone(&calls))));
        let mut receiver = hub.subscribe("session").await;
        hub.publish(UpdateVersion::V2, "session", json!(1)).await;
        assert_eq!(receiver.recv().await, Some(json!(1)));
        assert_eq!(*calls.lock().unwrap(), vec!["handler"]);
    }

    fn session_count(hub: &UpdateHub) -> usize {
        lock_subscribers(&hub.subscribers).len()
    }

    fn quiet_hub() -> UpdateHub {
        UpdateHub::new(Arc::new(Handler(Arc::new(StdMutex::new(Vec::new())))))
    }

    #[tokio::test]
    async fn dropping_last_subscriber_removes_session_without_publish() {
        let hub = quiet_hub();
        let first = hub.subscribe("session").await;
        let mut second = hub.subscribe("session").await;
        let other = hub.subscribe("other").await;
        assert_eq!(session_count(&hub), 2);
        drop(first);
        assert_eq!(lock_subscribers(&hub.subscribers)["session"].len(), 1);
        hub.publish(UpdateVersion::V2, "session", json!(1)).await;
        assert_eq!(second.recv().await, Some(json!(1)));
        drop(second);
        assert_eq!(session_count(&hub), 1);
        drop(other);
        assert_eq!(session_count(&hub), 0);
        let mut again = hub.subscribe("session").await;
        hub.publish(UpdateVersion::V2, "session", json!(2)).await;
        assert_eq!(again.recv().await, Some(json!(2)));
    }

    #[tokio::test]
    async fn publish_removes_session_of_explicitly_closed_receiver() {
        let hub = quiet_hub();
        let mut receiver = hub.subscribe("session").await;
        receiver.close();
        hub.publish(UpdateVersion::V2, "session", json!(1)).await;
        assert_eq!(session_count(&hub), 0);
    }

    #[tokio::test]
    async fn unread_subscriber_is_disconnected_without_blocking_publish() {
        let hub = quiet_hub();
        let mut slow = hub.subscribe("session").await;
        let mut fast = hub.subscribe("session").await;
        for index in 0..=UPDATE_QUEUE_CAPACITY {
            hub.publish(UpdateVersion::V2, "session", json!(index))
                .await;
            assert_eq!(fast.recv().await, Some(json!(index)));
        }
        assert!(slow.lagged());
        assert!(!fast.lagged());
        assert_eq!(lock_subscribers(&hub.subscribers)["session"].len(), 1);
        // The queued prefix is delivered without gaps, then the stream ends.
        for index in 0..UPDATE_QUEUE_CAPACITY {
            assert_eq!(slow.recv().await, Some(json!(index)));
        }
        assert_eq!(slow.recv().await, None);
    }

    #[tokio::test]
    async fn dropping_hub_ends_subscriber_streams() {
        let hub = quiet_hub();
        let mut receiver = hub.subscribe("session").await;
        drop(hub);
        assert_eq!(receiver.recv().await, None);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn concurrent_drop_never_removes_a_new_subscriber() {
        let hub = Arc::new(quiet_hub());
        for round in 0..500 {
            let leaving = hub.subscribe("session").await;
            let joining = Arc::clone(&hub);
            let join = tokio::spawn(async move { joining.subscribe("session").await });
            let drop_task = tokio::spawn(async move { drop(leaving) });
            let mut joined = join.await.unwrap();
            drop_task.await.unwrap();
            hub.publish(UpdateVersion::V2, "session", json!(round))
                .await;
            assert_eq!(joined.try_recv().ok(), Some(json!(round)));
            drop(joined);
            assert_eq!(session_count(&hub), 0);
        }
    }

    struct Initializer {
        version: u64,
        calls: Arc<StdMutex<Vec<u64>>>,
    }
    impl ConnHandler for Initializer {
        fn on_request<'a>(
            &'a self,
            _id: &'a RequestId,
            method: &'a str,
            params: Value,
            _cancel: CancellationToken,
        ) -> AdmissionFuture<'a> {
            Box::pin(async move {
                if method == "initialize" {
                    self.calls
                        .lock()
                        .unwrap()
                        .push(params["protocolVersion"].as_u64().unwrap());
                    Disposition::Respond(json!({"protocolVersion": self.version}))
                } else {
                    Disposition::Unhandled
                }
            })
        }
        fn on_notify<'a>(&'a self, _method: &'a str, _params: Value) -> NotificationFuture<'a> {
            Box::pin(async {})
        }
    }

    #[tokio::test]
    async fn negotiates_with_v1_fallback_and_dispatches_updates() {
        let (client_transport, server_transport) = new_memory_pipe(8);
        let calls = Arc::new(StdMutex::new(Vec::new()));
        let seen = Arc::new(StdMutex::new(Vec::new()));
        let client = Client::new(
            Arc::new(client_transport),
            Arc::new(Handler(Arc::clone(&seen))),
        );
        let server = Conn::new(
            Arc::new(server_transport),
            Dialect::acp(),
            Arc::new(Initializer {
                version: 1,
                calls: Arc::clone(&calls),
            }),
            None,
        );
        client
            .negotiate(
                &CancellationToken::new(),
                json!({"protocolVersion":2}),
                Some(json!({"protocolVersion":1})),
            )
            .await
            .unwrap();
        assert_eq!(client.version(), Some(1));
        assert_eq!(*calls.lock().unwrap(), vec![2, 1]);
        let mut updates = client.updates().subscribe("s").await;
        server
            .notify(
                "session/update",
                json!({"sessionId":"s", "update":{"sessionUpdate":"future"}}),
            )
            .unwrap();
        assert_eq!(updates.recv().await.unwrap()["sessionId"], "s");
        client.close().await;
        server.close().await;
    }

    #[tokio::test]
    async fn rejects_unsupported_version_and_unadvertised_request() {
        let (a, b) = new_memory_pipe(8);
        let client = Client::new(
            Arc::new(a),
            Arc::new(Handler(Arc::new(StdMutex::new(Vec::new())))),
        );
        let server = Conn::new(
            Arc::new(b),
            Dialect::acp(),
            Arc::new(Initializer {
                version: 3,
                calls: Arc::new(StdMutex::new(Vec::new())),
            }),
            None,
        );
        let result = client
            .negotiate(
                &CancellationToken::new(),
                json!({"protocolVersion":2}),
                None,
            )
            .await;
        assert_eq!(result.unwrap_err().code, -32022);
        assert_eq!(
            server
                .call(&CancellationToken::new(), "fs/read_text_file", json!({}))
                .await
                .unwrap_err()
                .code,
            -32601
        );
        client.close().await;
        server.close().await;
    }
}
