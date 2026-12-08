//! Bidirectional JSON-RPC connection.

use std::{
    collections::HashMap,
    future::Future,
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicI64, Ordering},
    },
    time::Duration,
};

use serde_json::{Value, json};
use tokio::{
    sync::{mpsc, oneshot, watch},
    task::{JoinHandle, JoinSet},
};
use tokio_util::sync::CancellationToken;

use crate::{
    transport::Transport,
    wire::{
        AcpError, Dialect, ErrorCode, RequestId, ResponseOutcome, WireMessage, encode_message,
        parse_message,
    },
};

pub type HandlerFuture =
    Pin<Box<dyn Future<Output = Result<Value, HandlerError>> + Send + 'static>>;
pub type AdmissionFuture<'a> = Pin<Box<dyn Future<Output = Disposition> + Send + 'a>>;
pub type NotificationFuture<'a> = Pin<Box<dyn Future<Output = ()> + Send + 'a>>;

#[derive(Debug)]
pub enum HandlerError {
    Protocol(AcpError),
    Cancelled,
    Internal(String),
}

pub enum Disposition {
    Respond(Value),
    Reject(AcpError),
    Run(HandlerFuture),
    Unhandled,
}

/// Admission and notifications run on the ingress task, in arrival order.
pub trait ConnHandler: Send + Sync {
    fn on_request<'a>(
        &'a self,
        id: &'a RequestId,
        method: &'a str,
        params: Value,
        cancel: CancellationToken,
    ) -> AdmissionFuture<'a>;
    fn on_notify<'a>(&'a self, method: &'a str, params: Value) -> NotificationFuture<'a>;
}

pub trait LineObserver: Send + Sync {
    fn on_line(&self, line: &[u8]);
}

/// How long a cancelled call whose request already reached the writer waits for
/// the peer to settle it before giving up.
pub const CANCEL_SETTLE_GRACE: Duration = Duration::from_secs(5);

type Reply = Result<Value, AcpError>;
#[derive(Default)]
struct State {
    pending: HashMap<RequestId, Pending>,
    in_flight: HashMap<RequestId, CancellationToken>,
}

struct Pending {
    sender: oneshot::Sender<Reply>,
    started: bool,
}

struct Outbound {
    message: WireMessage,
    request: Option<(RequestId, CancellationToken, CancellationToken)>,
}

struct Writer(mpsc::UnboundedSender<Outbound>);

impl Writer {
    fn send(&self, message: WireMessage) -> Result<(), ()> {
        self.0
            .send(Outbound {
                message,
                request: None,
            })
            .map_err(|_| ())
    }
}

struct Inner {
    dialect: Dialect,
    state: Mutex<State>,
    next_id: AtomicI64,
    writer: Writer,
    closed: CancellationToken,
    done: watch::Sender<bool>,
    cancel_grace: Duration,
}

/// Concurrent connection; use [`Conn::close`] to wait for shutdown.
#[derive(Clone)]
pub struct Conn(Arc<Inner>);

fn closed_error() -> AcpError {
    AcpError::new(ErrorCode::InternalError, "connection closed")
}
fn cancelled_error() -> AcpError {
    AcpError::new(ErrorCode::RequestCancelled, "request cancelled")
}

struct PendingGuard {
    inner: Arc<Inner>,
    id: RequestId,
}

impl Drop for PendingGuard {
    fn drop(&mut self) {
        self.inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .pending
            .remove(&self.id);
    }
}

fn internal_error() -> AcpError {
    AcpError::new(ErrorCode::InternalError, "internal error")
}
fn response(id: RequestId, result: Result<Value, HandlerError>) -> WireMessage {
    let outcome = match result {
        Ok(value) => ResponseOutcome::Result(Some(value)),
        Err(HandlerError::Protocol(error)) => ResponseOutcome::Error(error),
        Err(HandlerError::Cancelled) => ResponseOutcome::Error(AcpError::new(
            ErrorCode::RequestCancelled,
            "request cancelled",
        )),
        Err(HandlerError::Internal(_)) => ResponseOutcome::Error(internal_error()),
    };
    WireMessage::Response { id, outcome }
}

impl Conn {
    #[must_use]
    pub fn new(
        transport: Arc<dyn Transport>,
        dialect: Dialect,
        handler: Arc<dyn ConnHandler>,
        observer: Option<Arc<dyn LineObserver>>,
    ) -> Self {
        Self::with_cancel_grace(transport, dialect, handler, observer, CANCEL_SETTLE_GRACE)
    }

    fn with_cancel_grace(
        transport: Arc<dyn Transport>,
        dialect: Dialect,
        handler: Arc<dyn ConnHandler>,
        observer: Option<Arc<dyn LineObserver>>,
        cancel_grace: Duration,
    ) -> Self {
        let (writer, rx) = mpsc::unbounded_channel();
        let (done, _) = watch::channel(false);
        let inner = Arc::new(Inner {
            dialect,
            state: Mutex::new(State::default()),
            next_id: AtomicI64::new(0),
            writer: Writer(writer),
            closed: CancellationToken::new(),
            done,
            cancel_grace,
        });
        let writer_task = tokio::spawn(write_loop(Arc::clone(&inner), Arc::clone(&transport), rx));
        tokio::spawn(read_loop(
            Arc::clone(&inner),
            transport,
            handler,
            observer,
            writer_task,
        ));
        Self(inner)
    }

    /// Send a request and wait for its response.
    ///
    /// Cancelling `cancel` drops a request that has not been written yet. For a
    /// written request the peer is asked to cancel (if the dialect supports it)
    /// and has [`CANCEL_SETTLE_GRACE`] to answer; after that the call returns a
    /// request-cancelled error, the outcome on the peer is unknown, and a late
    /// response is discarded.
    pub async fn call(&self, cancel: &CancellationToken, method: &str, params: Value) -> Reply {
        self.call_with_admission_cancel(cancel, cancel, method, params)
            .await
    }

    /// Also reject a queued request when the enclosing operation is cancelled.
    pub async fn call_with_admission_cancel(
        &self,
        cancel: &CancellationToken,
        admission_cancel: &CancellationToken,
        method: &str,
        params: Value,
    ) -> Reply {
        let id = self
            .0
            .next_id
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |v| v.checked_add(1))
            .map(RequestId::Int)
            .map_err(|_| internal_error())?;
        let (sender, receiver) = oneshot::channel();
        {
            let mut state = self.0.state.lock().unwrap_or_else(|e| e.into_inner());
            if self.0.closed.is_cancelled() {
                return Err(closed_error());
            }
            state.pending.insert(
                id.clone(),
                Pending {
                    sender,
                    started: false,
                },
            );
            if self
                .0
                .writer
                .0
                .send(Outbound {
                    message: WireMessage::Request {
                        id: id.clone(),
                        method: method.to_owned(),
                        params,
                    },
                    request: Some((id.clone(), cancel.clone(), admission_cancel.clone())),
                })
                .is_err()
            {
                state.pending.remove(&id);
                return Err(closed_error());
            }
        }
        let _guard = PendingGuard {
            inner: Arc::clone(&self.0),
            id: id.clone(),
        };
        tokio::pin!(receiver);
        tokio::select! {
            result = &mut receiver => result.unwrap_or_else(|_| Err(closed_error())),
            () = cancel.cancelled() => {
                let queued = {
                    let mut state = self.0.state.lock().unwrap_or_else(|e| e.into_inner());
                    match state.pending.get(&id) {
                        Some(pending) if !pending.started => {
                            state.pending.remove(&id);
                            true
                        }
                        Some(_) => {
                            if self.0.dialect.supports_cancel {
                                let _ = self.0.writer.send(WireMessage::Notification { method: "$/cancel_request".to_owned(), params: json!({"requestId": id}) });
                            }
                            false
                        }
                        None => false,
                    }
                };
                if queued {
                    return Err(cancelled_error());
                }
                // The notification above is only queued, so a stuck peer cannot
                // block here; this bounds the wait for it to settle the request.
                // `_guard` removes the pending entry if we give up.
                match tokio::time::timeout(self.0.cancel_grace, &mut receiver).await {
                    Ok(result) => result.unwrap_or_else(|_| Err(closed_error())),
                    Err(_) => Err(cancelled_error()),
                }
            }
        }
    }

    pub fn notify(&self, method: &str, params: Value) -> Result<(), AcpError> {
        if self.0.closed.is_cancelled() {
            return Err(closed_error());
        }
        self.0
            .writer
            .send(WireMessage::Notification {
                method: method.to_owned(),
                params,
            })
            .map_err(|_| closed_error())
    }

    pub async fn close(&self) {
        let mut done = self.0.done.subscribe();
        self.0.closed.cancel();
        while !*done.borrow_and_update() {
            if done.changed().await.is_err() {
                break;
            }
        }
    }
}

async fn write_loop(
    inner: Arc<Inner>,
    transport: Arc<dyn Transport>,
    mut rx: mpsc::UnboundedReceiver<Outbound>,
) {
    loop {
        let message = tokio::select! {
            () = inner.closed.cancelled() => break,
            message = rx.recv() => match message { Some(value) => value, None => break },
        };
        if let Some((id, cancel, admission_cancel)) = &message.request {
            let mut state = inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if cancel.is_cancelled() || admission_cancel.is_cancelled() {
                if let Some(pending) = state.pending.remove(id) {
                    let _ = pending.sender.send(Err(cancelled_error()));
                }
                continue;
            }
            let Some(pending) = state.pending.get_mut(id) else {
                continue;
            };
            pending.started = true;
        }
        let Ok(bytes) = encode_message(inner.dialect, &message.message) else {
            inner.closed.cancel();
            break;
        };
        if transport.write_line(&bytes).await.is_err() {
            inner.closed.cancel();
            break;
        }
    }
}

async fn read_loop(
    inner: Arc<Inner>,
    transport: Arc<dyn Transport>,
    handler: Arc<dyn ConnHandler>,
    observer: Option<Arc<dyn LineObserver>>,
    writer_task: JoinHandle<()>,
) {
    let mut tasks = JoinSet::new();
    let mut task_requests = HashMap::new();
    loop {
        tokio::select! {
            biased;
            () = inner.closed.cancelled() => break,
            Some(completed) = tasks.join_next_with_id(), if !tasks.is_empty() => {
                let (task_id, outcome) = match completed {
                    Ok((task_id, outcome)) => (task_id, outcome),
                    Err(error) => (error.id(), Err(HandlerError::Internal("request task failed".into()))),
                };
                if let Some(id) = task_requests.remove(&task_id)
                    && inner.state.lock().unwrap_or_else(|e| e.into_inner()).in_flight.remove(&id).is_some() {
                    let _ = inner.writer.send(response(id, outcome));
                }
            }
            line = transport.read_line() => {
                let Ok(Some(line)) = line else { break; };
                if let Some(observer) = &observer { observer.on_line(&line); }
                match parse_message(inner.dialect, &line) {
                    WireMessage::Response { id, outcome } => {
                        if let Some(pending) = inner.state.lock().unwrap_or_else(|e| e.into_inner()).pending.remove(&id) {
                            let result = match outcome { ResponseOutcome::Result(value) => Ok(value.unwrap_or(Value::Null)), ResponseOutcome::Error(error) => Err(error) };
                            let _ = pending.sender.send(result);
                        }
                    }
                    WireMessage::Notification { method, params } if method == "$/cancel_request" && inner.dialect.supports_cancel => {
                        if let Some(id) = params.get("requestId").and_then(|v| serde_json::from_value::<RequestId>(v.clone()).ok())
                            && let Some(token) = inner.state.lock().unwrap_or_else(|e| e.into_inner()).in_flight.get(&id) {
                            token.cancel();
                        }
                    }
                    WireMessage::Notification { method, params } => handler.on_notify(&method, params).await,
                    WireMessage::Request { id, method, params } => {
                        if inner.state.lock().unwrap_or_else(|e| e.into_inner()).in_flight.contains_key(&id) {
                            let _ = inner.writer.send(response(id, Err(HandlerError::Protocol(AcpError::new(ErrorCode::InvalidRequest, "duplicate request id")))));
                            continue;
                        }
                        let cancel = inner.closed.child_token();
                        match handler.on_request(&id, &method, params, cancel.clone()).await {
                            Disposition::Respond(value) => { let _ = inner.writer.send(response(id, Ok(value))); }
                            Disposition::Reject(error) => { let _ = inner.writer.send(response(id, Err(HandlerError::Protocol(error)))); }
                            Disposition::Unhandled => { let error = AcpError::new(ErrorCode::MethodNotFound, format!("method not found: {method}")); let _ = inner.writer.send(response(id, Err(HandlerError::Protocol(error)))); }
                            Disposition::Run(future) => {
                                inner.state.lock().unwrap_or_else(|e| e.into_inner()).in_flight.insert(id.clone(), cancel);
                                let task = tasks.spawn(future);
                                task_requests.insert(task.id(), id);
                            }
                        }
                    }
                    WireMessage::ReplyError { id, error } => { let _ = inner.writer.send(WireMessage::ReplyError { id, error }); }
                    WireMessage::DropUnaddressedError => {}
                }
            }
        }
    }
    inner.closed.cancel();
    let _ = transport.close().await;
    {
        let mut state = inner.state.lock().unwrap_or_else(|e| e.into_inner());
        for (_, pending) in state.pending.drain() {
            let _ = pending.sender.send(Err(closed_error()));
        }
        for (_, token) in state.in_flight.drain() {
            token.cancel();
        }
    }
    while tasks.join_next().await.is_some() {}
    let _ = writer_task.await;
    inner.done.send_replace(true);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transport::new_memory_pipe;

    struct Echo;
    impl ConnHandler for Echo {
        fn on_request<'a>(
            &'a self,
            _id: &'a RequestId,
            _method: &'a str,
            params: Value,
            _cancel: CancellationToken,
        ) -> AdmissionFuture<'a> {
            Box::pin(async move { Disposition::Respond(params) })
        }
        fn on_notify<'a>(&'a self, _method: &'a str, _params: Value) -> NotificationFuture<'a> {
            Box::pin(async {})
        }
    }

    struct PanicHandler;
    impl ConnHandler for PanicHandler {
        fn on_request<'a>(
            &'a self,
            _id: &'a RequestId,
            _method: &'a str,
            _params: Value,
            _cancel: CancellationToken,
        ) -> AdmissionFuture<'a> {
            Box::pin(async { Disposition::Run(Box::pin(async { panic!("test handler panic") })) })
        }
        fn on_notify<'a>(&'a self, _method: &'a str, _params: Value) -> NotificationFuture<'a> {
            Box::pin(async {})
        }
    }

    #[tokio::test]
    async fn queued_cancel_and_drop_do_not_reach_peer() {
        let (a, b) = new_memory_pipe(1);
        let conn = Conn::new(Arc::new(a), Dialect::acp(), Arc::new(Echo), None);
        conn.notify("first", json!({})).unwrap();
        conn.notify("blocking", json!({})).unwrap();
        // FIFO delivery and the one-slot channel keep the second frame ahead
        // of both requests until the peer begins reading.
        tokio::task::yield_now().await;
        let cancel = CancellationToken::new();
        let c = conn.clone();
        let token = cancel.clone();
        let cancelled = tokio::spawn(async move { c.call(&token, "cancelled", json!({})).await });
        loop {
            if conn.0.state.lock().unwrap().pending.len() == 1 {
                break;
            }
            tokio::task::yield_now().await;
        }
        cancel.cancel();
        assert_eq!(cancelled.await.unwrap().unwrap_err().code, -32800);
        let c = conn.clone();
        let dropped = tokio::spawn(async move {
            c.call(&CancellationToken::new(), "dropped", json!({}))
                .await
        });
        loop {
            if conn.0.state.lock().unwrap().pending.len() == 1 {
                break;
            }
            tokio::task::yield_now().await;
        }
        dropped.abort();
        let _ = dropped.await;
        assert!(conn.0.state.lock().unwrap().pending.is_empty());
        conn.notify("last", json!({})).unwrap();
        for expected in ["first", "blocking", "last"] {
            let line = tokio::time::timeout(std::time::Duration::from_secs(2), b.read_line())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            let message: Value = serde_json::from_slice(&line).unwrap();
            assert_eq!(message["method"], expected);
        }
        assert!(
            tokio::time::timeout(std::time::Duration::from_millis(50), b.read_line())
                .await
                .is_err()
        );
        conn.close().await;
    }

    #[tokio::test]
    async fn started_cancel_and_out_of_order_responses_are_correlated() {
        let (a, b) = new_memory_pipe(4);
        let conn = Conn::new(Arc::new(a), Dialect::acp(), Arc::new(Echo), None);
        let cancel = CancellationToken::new();
        let c = conn.clone();
        let token = cancel.clone();
        let first = tokio::spawn(async move { c.call(&token, "first", json!({})).await });
        let first_line = b.read_line().await.unwrap().unwrap();
        let first_id = serde_json::from_slice::<Value>(&first_line).unwrap()["id"].clone();
        let c = conn.clone();
        let second =
            tokio::spawn(
                async move { c.call(&CancellationToken::new(), "second", json!({})).await },
            );
        let second_line = b.read_line().await.unwrap().unwrap();
        let second_id = serde_json::from_slice::<Value>(&second_line).unwrap()["id"].clone();
        cancel.cancel();
        let cancellation: Value =
            serde_json::from_slice(&b.read_line().await.unwrap().unwrap()).unwrap();
        assert_eq!(cancellation["method"], "$/cancel_request");
        assert_eq!(cancellation["params"]["requestId"], first_id);
        b.write_line(
            &serde_json::to_vec(&json!({"jsonrpc":"2.0", "id":second_id, "result":"second"}))
                .unwrap(),
        )
        .await
        .unwrap();
        b.write_line(
            &serde_json::to_vec(&json!({"jsonrpc":"2.0", "id":first_id, "result":"first"}))
                .unwrap(),
        )
        .await
        .unwrap();
        assert_eq!(second.await.unwrap().unwrap(), json!("second"));
        assert_eq!(first.await.unwrap().unwrap(), json!("first"));
        assert!(conn.0.state.lock().unwrap().pending.is_empty());
        conn.close().await;
    }

    #[tokio::test]
    async fn cancellation_during_partial_stream_frame_preserves_framing() {
        use crate::transport::StreamTransport;
        use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

        tokio::time::timeout(std::time::Duration::from_secs(10), async {
            let (client, peer) = tokio::io::duplex(64);
            let (reader, writer) = tokio::io::split(client);
            let conn = Conn::new(
                Arc::new(StreamTransport::new(reader, writer, 16384)),
                Dialect::acp(),
                Arc::new(Echo),
                None,
            );
            let (peer_reader, mut peer_writer) = tokio::io::split(peer);
            let mut peer_reader = BufReader::new(peer_reader);
            let payload = "x".repeat(4096);
            let cancel = CancellationToken::new();
            let c = conn.clone();
            let token = cancel.clone();
            let sent = payload.clone();
            let first =
                tokio::spawn(async move { c.call(&token, "first", json!({"text": sent})).await });
            let mut prefix = [0];
            peer_reader.read_exact(&mut prefix).await.unwrap();
            cancel.cancel();
            let mut frame = prefix.to_vec();
            peer_reader.read_until(b'\n', &mut frame).await.unwrap();
            let request: Value = serde_json::from_slice(&frame).unwrap();
            assert_eq!(request["method"], "first");
            assert_eq!(request["params"]["text"], payload);
            let id = request["id"].clone();
            frame.clear();
            peer_reader.read_until(b'\n', &mut frame).await.unwrap();
            let cancellation: Value = serde_json::from_slice(&frame).unwrap();
            assert_eq!(cancellation["method"], "$/cancel_request");
            assert_eq!(cancellation["params"]["requestId"], id);
            let response = format!(
                "{}\n",
                json!({"jsonrpc":"2.0", "id":id, "result":"first-result"})
            );
            peer_writer.write_all(response.as_bytes()).await.unwrap();
            assert_eq!(first.await.unwrap().unwrap(), json!("first-result"));
            let c = conn.clone();
            let second = tokio::spawn(async move {
                c.call(&CancellationToken::new(), "second", json!({})).await
            });
            frame.clear();
            peer_reader.read_until(b'\n', &mut frame).await.unwrap();
            let request: Value = serde_json::from_slice(&frame).unwrap();
            assert_eq!(request["method"], "second");
            let response = format!(
                "{}\n",
                json!({"jsonrpc":"2.0", "id":request["id"], "result":"second-result"})
            );
            peer_writer.write_all(response.as_bytes()).await.unwrap();
            assert_eq!(second.await.unwrap().unwrap(), json!("second-result"));
            conn.close().await;
        })
        .await
        .unwrap();
    }

    const TEST_GRACE: Duration = Duration::from_millis(100);
    const TEST_DEADLINE: Duration = Duration::from_secs(5);

    fn short_grace_conn(transport: Arc<dyn Transport>, dialect: Dialect) -> Conn {
        Conn::with_cancel_grace(transport, dialect, Arc::new(Echo), None, TEST_GRACE)
    }

    #[tokio::test]
    async fn unanswered_cancel_gives_up_and_ignores_late_response() {
        for dialect in [Dialect::acp(), Dialect::codex_app_server()] {
            let (a, b) = new_memory_pipe(4);
            let conn = short_grace_conn(Arc::new(a), dialect);
            let cancel = CancellationToken::new();
            let c = conn.clone();
            let token = cancel.clone();
            let call = tokio::spawn(async move { c.call(&token, "stuck", json!({})).await });
            let request: Value =
                serde_json::from_slice(&b.read_line().await.unwrap().unwrap()).unwrap();
            cancel.cancel();
            let error = tokio::time::timeout(TEST_DEADLINE, call)
                .await
                .unwrap()
                .unwrap()
                .unwrap_err();
            assert_eq!(error.code, -32800);
            assert!(conn.0.state.lock().unwrap().pending.is_empty());

            if dialect.supports_cancel {
                let notice: Value =
                    serde_json::from_slice(&b.read_line().await.unwrap().unwrap()).unwrap();
                assert_eq!(notice["method"], "$/cancel_request");
            }
            let late = json!({"jsonrpc":"2.0", "id":request["id"], "result":"late"});
            b.write_line(&serde_json::to_vec(&late).unwrap())
                .await
                .unwrap();
            let c = conn.clone();
            let next =
                tokio::spawn(
                    async move { c.call(&CancellationToken::new(), "next", json!({})).await },
                );
            // The first frame after any cancel notice is the next request, so
            // the late response provoked no traffic.
            let request: Value =
                serde_json::from_slice(&b.read_line().await.unwrap().unwrap()).unwrap();
            assert_eq!(request["method"], "next");
            let reply = json!({"jsonrpc":"2.0", "id":request["id"], "result":"fresh"});
            b.write_line(&serde_json::to_vec(&reply).unwrap())
                .await
                .unwrap();
            let result = tokio::time::timeout(TEST_DEADLINE, next).await.unwrap();
            assert_eq!(result.unwrap().unwrap(), json!("fresh"));
            conn.close().await;
        }
    }

    #[tokio::test]
    async fn cancel_returns_while_the_writer_is_stuck_on_the_peer() {
        use crate::transport::StreamTransport;
        use tokio::io::AsyncReadExt;

        let (client, mut peer) = tokio::io::duplex(64);
        let (reader, writer) = tokio::io::split(client);
        let conn = short_grace_conn(
            Arc::new(StreamTransport::new(reader, writer, 16384)),
            Dialect::acp(),
        );
        let cancel = CancellationToken::new();
        let c = conn.clone();
        let token = cancel.clone();
        let call = tokio::spawn(async move {
            c.call(&token, "huge", json!({"text": "x".repeat(4096)}))
                .await
        });
        // Read one byte, then never again: the request frame stays half written
        // and the cancel notification can never reach the wire.
        let mut prefix = [0];
        peer.read_exact(&mut prefix).await.unwrap();
        cancel.cancel();
        let error = tokio::time::timeout(TEST_DEADLINE, call)
            .await
            .unwrap()
            .unwrap()
            .unwrap_err();
        assert_eq!(error.code, -32800);
        assert!(conn.0.state.lock().unwrap().pending.is_empty());
        tokio::time::timeout(TEST_DEADLINE, conn.close())
            .await
            .unwrap();
    }

    #[tokio::test]
    async fn prompt_response_after_cancel_is_kept_without_cancel_support() {
        let (a, b) = new_memory_pipe(4);
        let conn = Conn::new(
            Arc::new(a),
            Dialect::codex_app_server(),
            Arc::new(Echo),
            None,
        );
        let cancel = CancellationToken::new();
        let c = conn.clone();
        let token = cancel.clone();
        let call = tokio::spawn(async move { c.call(&token, "slow", json!({})).await });
        let request: Value =
            serde_json::from_slice(&b.read_line().await.unwrap().unwrap()).unwrap();
        cancel.cancel();
        tokio::task::yield_now().await;
        let reply = json!({"id":request["id"], "result":"settled"});
        b.write_line(&serde_json::to_vec(&reply).unwrap())
            .await
            .unwrap();
        let result = tokio::time::timeout(TEST_DEADLINE, call).await.unwrap();
        assert_eq!(result.unwrap().unwrap(), json!("settled"));
        conn.close().await;
    }

    #[tokio::test]
    async fn handler_panic_resolves_pending_request() {
        let (a, b) = new_memory_pipe(4);
        let a = Conn::new(Arc::new(a), Dialect::acp(), Arc::new(Echo), None);
        let b = Conn::new(Arc::new(b), Dialect::acp(), Arc::new(PanicHandler), None);
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(2),
            a.call(&CancellationToken::new(), "panic", json!({})),
        )
        .await
        .unwrap();
        assert_eq!(result.unwrap_err().code, -32603);
        a.close().await;
        b.close().await;
    }

    #[tokio::test]
    async fn bidirectional_call_and_idempotent_close() {
        let (a, b) = new_memory_pipe(4);
        let a = Conn::new(Arc::new(a), Dialect::acp(), Arc::new(Echo), None);
        let b = Conn::new(Arc::new(b), Dialect::acp(), Arc::new(Echo), None);
        assert_eq!(
            a.call(&CancellationToken::new(), "echo", json!({"x": 1}))
                .await
                .unwrap(),
            json!({"x": 1})
        );
        assert_eq!(
            b.call(&CancellationToken::new(), "echo", json!([1]))
                .await
                .unwrap(),
            json!([1])
        );
        a.close().await;
        a.close().await;
        b.close().await;
    }
}
