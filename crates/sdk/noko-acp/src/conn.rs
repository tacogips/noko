//! Bidirectional JSON-RPC connection.

use std::{
    collections::HashMap,
    future::Future,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicI64, Ordering},
    },
};

use serde_json::{Value, json};
use tokio::{
    sync::{Mutex, mpsc, oneshot, watch},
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

type Reply = Result<Value, AcpError>;
#[derive(Default)]
struct State {
    pending: HashMap<RequestId, oneshot::Sender<Reply>>,
    in_flight: HashMap<RequestId, CancellationToken>,
}

struct Inner {
    dialect: Dialect,
    state: Mutex<State>,
    next_id: AtomicI64,
    writer: mpsc::UnboundedSender<WireMessage>,
    closed: CancellationToken,
    done: watch::Sender<bool>,
}

/// Concurrent connection; use [`Conn::close`] to wait for shutdown.
#[derive(Clone)]
pub struct Conn(Arc<Inner>);

fn closed_error() -> AcpError {
    AcpError::new(ErrorCode::InternalError, "connection closed")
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
        let (writer, rx) = mpsc::unbounded_channel();
        let (done, _) = watch::channel(false);
        let inner = Arc::new(Inner {
            dialect,
            state: Mutex::new(State::default()),
            next_id: AtomicI64::new(0),
            writer,
            closed: CancellationToken::new(),
            done,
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

    pub async fn call(&self, cancel: &CancellationToken, method: &str, params: Value) -> Reply {
        let id = self
            .0
            .next_id
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |v| v.checked_add(1))
            .map(RequestId::Int)
            .map_err(|_| internal_error())?;
        let (sender, receiver) = oneshot::channel();
        {
            let mut state = self.0.state.lock().await;
            if self.0.closed.is_cancelled() {
                return Err(closed_error());
            }
            state.pending.insert(id.clone(), sender);
            if self
                .0
                .writer
                .send(WireMessage::Request {
                    id: id.clone(),
                    method: method.to_owned(),
                    params,
                })
                .is_err()
            {
                state.pending.remove(&id);
                return Err(closed_error());
            }
        }
        tokio::pin!(receiver);
        tokio::select! {
            result = &mut receiver => result.unwrap_or_else(|_| Err(closed_error())),
            () = cancel.cancelled() => {
                if self.0.dialect.supports_cancel {
                    let _ = self.0.writer.send(WireMessage::Notification { method: "$/cancel_request".to_owned(), params: json!({"requestId": id}) });
                }
                receiver.await.unwrap_or_else(|_| Err(closed_error()))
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
    mut rx: mpsc::UnboundedReceiver<WireMessage>,
) {
    loop {
        let message = tokio::select! {
            () = inner.closed.cancelled() => break,
            message = rx.recv() => match message { Some(value) => value, None => break },
        };
        let Ok(bytes) = encode_message(inner.dialect, &message) else {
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
                    && inner.state.lock().await.in_flight.remove(&id).is_some() {
                    let _ = inner.writer.send(response(id, outcome));
                }
            }
            line = transport.read_line() => {
                let Ok(Some(line)) = line else { break; };
                if let Some(observer) = &observer { observer.on_line(&line); }
                match parse_message(inner.dialect, &line) {
                    WireMessage::Response { id, outcome } => {
                        if let Some(sender) = inner.state.lock().await.pending.remove(&id) {
                            let result = match outcome { ResponseOutcome::Result(value) => Ok(value.unwrap_or(Value::Null)), ResponseOutcome::Error(error) => Err(error) };
                            let _ = sender.send(result);
                        }
                    }
                    WireMessage::Notification { method, params } if method == "$/cancel_request" && inner.dialect.supports_cancel => {
                        if let Some(id) = params.get("requestId").and_then(|v| serde_json::from_value::<RequestId>(v.clone()).ok())
                            && let Some(token) = inner.state.lock().await.in_flight.get(&id) {
                            token.cancel();
                        }
                    }
                    WireMessage::Notification { method, params } => handler.on_notify(&method, params).await,
                    WireMessage::Request { id, method, params } => {
                        if inner.state.lock().await.in_flight.contains_key(&id) {
                            let _ = inner.writer.send(response(id, Err(HandlerError::Protocol(AcpError::new(ErrorCode::InvalidRequest, "duplicate request id")))));
                            continue;
                        }
                        let cancel = inner.closed.child_token();
                        match handler.on_request(&id, &method, params, cancel.clone()).await {
                            Disposition::Respond(value) => { let _ = inner.writer.send(response(id, Ok(value))); }
                            Disposition::Reject(error) => { let _ = inner.writer.send(response(id, Err(HandlerError::Protocol(error)))); }
                            Disposition::Unhandled => { let error = AcpError::new(ErrorCode::MethodNotFound, format!("method not found: {method}")); let _ = inner.writer.send(response(id, Err(HandlerError::Protocol(error)))); }
                            Disposition::Run(future) => {
                                inner.state.lock().await.in_flight.insert(id.clone(), cancel);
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
        let mut state = inner.state.lock().await;
        for (_, sender) in state.pending.drain() {
            let _ = sender.send(Err(closed_error()));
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
