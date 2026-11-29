//! Cancellation-aware adapter for embedded client callbacks.
use std::{future::Future, pin::Pin, sync::Arc};

use noko_acp::{
    client::ClientHandler,
    wire::{AcpError, ErrorCode},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

type HandlerFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Drops in-flight callbacks when the host shuts down.
pub struct CancellingClientHandler {
    inner: Arc<dyn ClientHandler>,
    host_shutdown: CancellationToken,
}

impl CancellingClientHandler {
    pub fn new(inner: Arc<dyn ClientHandler>, host_shutdown: CancellationToken) -> Self {
        Self {
            inner,
            host_shutdown,
        }
    }
}

fn cancelled_reply(method: &str) -> Result<Value, AcpError> {
    if method == "session/request_permission" {
        Ok(json!({"outcome":{"outcome":"cancelled"}}))
    } else {
        Err(AcpError::new(
            ErrorCode::RequestCancelled,
            "request cancelled",
        ))
    }
}

impl ClientHandler for CancellingClientHandler {
    fn on_session_update_v1<'a>(&'a self, update: &'a Value) -> HandlerFuture<'a, ()> {
        Box::pin(async move {
            tokio::select! {
                biased;
                () = self.host_shutdown.cancelled() => {},
                () = self.inner.on_session_update_v1(update) => {},
            }
        })
    }

    fn on_session_update_v2<'a>(&'a self, update: &'a Value) -> HandlerFuture<'a, ()> {
        Box::pin(async move {
            tokio::select! {
                biased;
                () = self.host_shutdown.cancelled() => {},
                () = self.inner.on_session_update_v2(update) => {},
            }
        })
    }

    fn handle_request<'a>(
        &'a self,
        cancel: CancellationToken,
        method: &'a str,
        params: Value,
    ) -> HandlerFuture<'a, Result<Value, AcpError>> {
        Box::pin(async move {
            tokio::select! {
                biased;
                () = cancel.cancelled() => cancelled_reply(method),
                () = self.host_shutdown.cancelled() => cancelled_reply(method),
                result = self.inner.handle_request(cancel.clone(), method, params) => result,
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct DropGuard(Arc<AtomicUsize>);
    impl Drop for DropGuard {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }

    struct PendingHandler(Arc<AtomicUsize>);
    impl ClientHandler for PendingHandler {
        fn on_session_update_v1<'a>(&'a self, _: &'a Value) -> HandlerFuture<'a, ()> {
            Box::pin(async move {
                let _guard = DropGuard(self.0.clone());
                std::future::pending::<()>().await;
            })
        }
        fn on_session_update_v2<'a>(&'a self, update: &'a Value) -> HandlerFuture<'a, ()> {
            self.on_session_update_v1(update)
        }
        fn handle_request<'a>(
            &'a self,
            _: CancellationToken,
            _: &'a str,
            _: Value,
        ) -> HandlerFuture<'a, Result<Value, AcpError>> {
            Box::pin(async move {
                let _guard = DropGuard(self.0.clone());
                std::future::pending().await
            })
        }
    }

    #[tokio::test]
    async fn shutdown_drops_all_callback_kinds() {
        let dropped = Arc::new(AtomicUsize::new(0));
        let shutdown = CancellationToken::new();
        let handler = CancellingClientHandler::new(
            Arc::new(PendingHandler(dropped.clone())),
            shutdown.clone(),
        );
        let value = Value::Null;
        let v1 = handler.on_session_update_v1(&value);
        let v2 = handler.on_session_update_v2(&value);
        let request = handler.handle_request(
            CancellationToken::new(),
            "session/request_permission",
            Value::Null,
        );
        tokio::pin!(v1, v2, request);
        tokio::select! { biased; () = &mut v1 => panic!("unexpected completion"), () = &mut v2 => panic!("unexpected completion"), _ = &mut request => panic!("unexpected completion"), () = tokio::task::yield_now() => {} }
        shutdown.cancel();
        v1.await;
        v2.await;
        assert_eq!(
            request.await.unwrap(),
            json!({"outcome":{"outcome":"cancelled"}})
        );
        assert_eq!(dropped.load(Ordering::SeqCst), 3);
    }
}
