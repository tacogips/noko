//! Behavior of the bounded outbound queue.

use super::*;
use crate::transport::{MemoryPipe, new_memory_pipe};

const DEADLINE: Duration = Duration::from_secs(5);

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

fn tiny_conn(limits: Limits) -> (Conn, MemoryPipe) {
    let (a, b) = new_memory_pipe(1);
    let conn = Conn::with_limits(Arc::new(a), Dialect::acp(), Arc::new(Echo), None, limits);
    (conn, b)
}

fn one_slot() -> Limits {
    Limits {
        queue_capacity: 1,
        ..Limits::default()
    }
}

/// Fill the pipe, the writer's hand and the queue while the peer does not read.
async fn saturate(conn: &Conn) {
    for method in ["in-pipe", "in-writer", "in-queue"] {
        conn.notify(method, json!({})).unwrap();
        for _ in 0..8 {
            tokio::task::yield_now().await;
        }
    }
    assert_eq!(conn.0.writer.capacity(), 0);
}

async fn read_json(peer: &MemoryPipe) -> Value {
    let line = tokio::time::timeout(DEADLINE, peer.read_line())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    serde_json::from_slice(&line).unwrap()
}

#[tokio::test]
async fn notify_overflow_closes_the_connection() {
    let (conn, _peer) = tiny_conn(one_slot());
    saturate(&conn).await;
    let error = conn.notify("overflow", json!({})).unwrap_err();
    assert_eq!(error.message, "outbound queue full");
    assert_eq!(
        conn.notify("after", json!({})).unwrap_err().message,
        "connection closed"
    );
    tokio::time::timeout(DEADLINE, conn.close()).await.unwrap();
}

#[tokio::test]
async fn call_waits_for_queue_space() {
    let (conn, peer) = tiny_conn(one_slot());
    saturate(&conn).await;
    let c = conn.clone();
    let call =
        tokio::spawn(async move { c.call(&CancellationToken::new(), "call", json!({})).await });
    tokio::task::yield_now().await;
    assert!(conn.0.state.lock().unwrap().pending.is_empty());
    for expected in ["in-pipe", "in-writer", "in-queue"] {
        assert_eq!(read_json(&peer).await["method"], expected);
    }
    let request = read_json(&peer).await;
    assert_eq!(request["method"], "call");
    let reply = json!({"jsonrpc":"2.0", "id":request["id"], "result":"done"});
    peer.write_line(&serde_json::to_vec(&reply).unwrap())
        .await
        .unwrap();
    let result = tokio::time::timeout(DEADLINE, call).await.unwrap();
    assert_eq!(result.unwrap().unwrap(), json!("done"));
    conn.close().await;
}

#[tokio::test]
async fn cancel_and_close_release_a_call_waiting_for_space() {
    let (conn, _peer) = tiny_conn(one_slot());
    saturate(&conn).await;
    for close in [false, true] {
        let cancel = CancellationToken::new();
        let c = conn.clone();
        let token = cancel.clone();
        let call = tokio::spawn(async move { c.call(&token, "waiting", json!({})).await });
        tokio::task::yield_now().await;
        if close {
            conn.close().await;
        } else {
            cancel.cancel();
        }
        let error = tokio::time::timeout(DEADLINE, call)
            .await
            .unwrap()
            .unwrap()
            .unwrap_err();
        assert_eq!(error.code, if close { -32603 } else { -32800 });
        assert!(conn.0.state.lock().unwrap().pending.is_empty());
    }
}

#[tokio::test]
async fn a_peer_that_never_reads_replies_is_disconnected() {
    let (conn, peer) = tiny_conn(Limits {
        reply_stall: Duration::from_millis(100),
        ..one_slot()
    });
    saturate(&conn).await;
    let request = json!({"jsonrpc":"2.0", "id":1, "method":"echo"});
    peer.write_line(&serde_json::to_vec(&request).unwrap())
        .await
        .unwrap();
    tokio::time::timeout(DEADLINE, conn.0.closed.cancelled())
        .await
        .unwrap();
    tokio::time::timeout(DEADLINE, conn.close()).await.unwrap();
}

#[tokio::test]
async fn replies_are_delayed_rather_than_dropped() {
    let (conn, peer) = tiny_conn(one_slot());
    saturate(&conn).await;
    for id in 1..=3 {
        let request = json!({"jsonrpc":"2.0", "id":id, "method":"echo"});
        let line = serde_json::to_vec(&request).unwrap();
        tokio::time::timeout(DEADLINE, peer.write_line(&line))
            .await
            .unwrap()
            .unwrap();
        if id == 1 {
            for expected in ["in-pipe", "in-writer", "in-queue"] {
                assert_eq!(read_json(&peer).await["method"], expected);
            }
        }
        assert_eq!(read_json(&peer).await["id"], id);
    }
    conn.close().await;
}
