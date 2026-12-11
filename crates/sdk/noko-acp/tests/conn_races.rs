use std::{sync::Arc, time::Duration};

use noko_acp::{
    conn::{AdmissionFuture, Conn, ConnHandler, Disposition, HandlerError, NotificationFuture},
    transport::{Transport, new_memory_pipe},
    wire::{AcpError, Dialect, ErrorCode, RequestId},
};
use serde_json::{Value, json};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

struct Handler {
    admitted: Arc<Notify>,
    protocol_error: bool,
}

impl ConnHandler for Handler {
    fn on_request<'a>(
        &'a self,
        _id: &'a RequestId,
        _method: &'a str,
        _params: Value,
        cancel: CancellationToken,
    ) -> AdmissionFuture<'a> {
        let admitted = Arc::clone(&self.admitted);
        let protocol_error = self.protocol_error;
        Box::pin(async move {
            Disposition::Run(Box::pin(async move {
                admitted.notify_one();
                cancel.cancelled().await;
                if protocol_error {
                    Err(HandlerError::Protocol(AcpError::new(
                        ErrorCode::InvalidParams,
                        "rejected",
                    )))
                } else {
                    Ok(json!({"messageId": "settled"}))
                }
            }))
        })
    }

    fn on_notify<'a>(&'a self, _method: &'a str, _params: Value) -> NotificationFuture<'a> {
        Box::pin(async {})
    }
}

#[tokio::test]
async fn cancellation_preserves_settled_success_and_protocol_error() {
    for protocol_error in [false, true] {
        let admitted = Arc::new(Notify::new());
        let (a, b) = new_memory_pipe(4);
        let handler = Arc::new(Handler {
            admitted: Arc::clone(&admitted),
            protocol_error,
        });
        let caller = Conn::new(Arc::new(a), Dialect::acp(), handler.clone(), None);
        let peer = Conn::new(Arc::new(b), Dialect::acp(), handler, None);
        let cancel = CancellationToken::new();
        let call = caller.call(&cancel, "session/prompt", json!({}));
        tokio::pin!(call);
        tokio::select! {
            () = admitted.notified() => {}
            _ = &mut call => panic!("call completed before admission"),
            () = tokio::time::sleep(Duration::from_secs(2)) => panic!("admission timed out"),
        }
        cancel.cancel();
        let result = tokio::time::timeout(Duration::from_secs(2), call)
            .await
            .unwrap();
        if protocol_error {
            assert_eq!(result.unwrap_err().code, -32602);
        } else {
            assert_eq!(result.unwrap(), json!({"messageId": "settled"}));
        }
        caller.close().await;
        peer.close().await;
    }
}

#[tokio::test]
async fn close_fails_pending_call() {
    let admitted = Arc::new(Notify::new());
    let (a, b) = new_memory_pipe(4);
    let handler = Arc::new(Handler {
        admitted: Arc::clone(&admitted),
        protocol_error: false,
    });
    let caller = Conn::new(Arc::new(a), Dialect::acp(), handler.clone(), None);
    let peer = Conn::new(Arc::new(b), Dialect::acp(), handler, None);
    let cancel = CancellationToken::new();
    let call = caller.call(&cancel, "wait", json!({}));
    tokio::pin!(call);
    tokio::select! {
        () = admitted.notified() => {}
        _ = &mut call => panic!("call completed before admission"),
        () = tokio::time::sleep(Duration::from_secs(2)) => panic!("admission timed out"),
    }
    caller.close().await;
    let error = tokio::time::timeout(Duration::from_secs(2), call)
        .await
        .unwrap()
        .unwrap_err();
    assert_eq!(error.code, -32603);
    assert_eq!(error.message, "connection closed");
    peer.close().await;
}

#[tokio::test]
async fn silent_peer_cancellation_finishes_without_closing_connection() {
    let (a, b) = new_memory_pipe(4);
    let handler = Arc::new(Handler {
        admitted: Arc::new(Notify::new()),
        protocol_error: false,
    });
    let caller = Conn::new(Arc::new(a), Dialect::acp(), handler, None);
    let cancel = CancellationToken::new();
    let call = caller.call(&cancel, "silent", json!({}));
    tokio::pin!(call);
    tokio::select! {
        line = b.read_line() => { assert!(line.unwrap().is_some()); }
        _ = &mut call => panic!("call completed before request"),
    }
    cancel.cancel();
    // Bounded by the production cancel grace (`CANCEL_SETTLE_GRACE`, 5s).
    let result = tokio::time::timeout(Duration::from_secs(10), call)
        .await
        .unwrap();
    assert_eq!(result.unwrap_err().code, -32800);
    caller.notify("still-open", json!({})).unwrap();
    caller.close().await;
}

/// Exercises the production grace period through the public constructor: a peer
/// that never answers (and ignores any cancel request) cannot hang the caller.
#[tokio::test]
async fn cancelled_call_returns_when_peer_never_answers() {
    async fn run(dialect: Dialect) {
        let (a, b) = new_memory_pipe(4);
        let handler = Arc::new(Handler {
            admitted: Arc::new(Notify::new()),
            protocol_error: false,
        });
        let caller = Conn::new(Arc::new(a), dialect, handler, None);
        let cancel = CancellationToken::new();
        let call = caller.call(&cancel, "wait", json!({}));
        let drive = async {
            b.read_line().await.unwrap().unwrap();
            cancel.cancel();
        };
        let (result, ()) =
            tokio::time::timeout(Duration::from_secs(20), async { tokio::join!(call, drive) })
                .await
                .expect("cancelled call hung");
        assert_eq!(result.unwrap_err().code, -32800);
        caller.close().await;
    }
    tokio::join!(run(Dialect::acp()), run(Dialect::codex_app_server()));
}
