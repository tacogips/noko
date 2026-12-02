//! Local operator-only JSON-lines protocol.
//!
//! A client write-side half-close ends the connection, cancelling the active
//! request and discarding any queued requests.
use serde_json::{Value, json};
use std::{future::Future, sync::Arc};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{UnixListener, UnixStream},
};
use tokio_util::sync::CancellationToken;

pub(crate) struct ServeState {
    pub(crate) execution: Arc<crate::composition::execution_factory::RequestExecutionFactory>,
    pub(crate) cancel: CancellationToken,
}

pub(super) async fn serve(
    listener: UnixListener,
    token: String,
    state: Arc<ServeState>,
    cancel: CancellationToken,
) -> Result<(), String> {
    let token = Arc::new(token);
    let mut tasks = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            () = cancel.cancelled() => break,
            _ = tasks.join_next(), if !tasks.is_empty() => {},
            accepted = listener.accept(), if tasks.len() < 32 => {
                let (stream, _) = accepted.map_err(|e| e.to_string())?;
                if stream.peer_cred().map_or(true, |cred| cred.uid() != noko_fsafe::current_euid()) { continue; }
                let token = token.clone();
                let state = state.clone();
                let child = cancel.child_token();
                tasks.spawn(async move {
                    connection(stream, &child, |line| {
                        let token = token.clone();
                        let state = state.clone();
                        let child = child.clone();
                        async move { request(&line, &token, &state, &child).await }
                    }).await;
                    child.cancel();
                });
            }
        }
    }
    tasks.shutdown().await;
    Ok(())
}

const MAX_LINE: usize = 65536;

// Keep bytes read while a request is running even if that request finishes first.
async fn connection<F, Fut>(stream: UnixStream, cancel: &CancellationToken, mut dispatch: F)
where
    F: FnMut(Vec<u8>) -> Fut,
    Fut: Future<Output = Value>,
{
    connection_observed(stream, cancel, &mut dispatch, |_| {}).await;
}

async fn connection_observed<F, Fut, O>(
    stream: UnixStream,
    cancel: &CancellationToken,
    mut dispatch: F,
    mut observed: O,
) where
    F: FnMut(Vec<u8>) -> Fut,
    Fut: Future<Output = Value>,
    O: FnMut(&[u8]),
{
    let (mut read, mut write) = stream.into_split();
    let mut buffered = Vec::new();
    let mut chunk = [0; 4096];
    loop {
        let line = loop {
            if let Some(end) = buffered.iter().position(|byte| *byte == b'\n') {
                if end + 1 > MAX_LINE {
                    return;
                }
                break buffered.drain(..=end).collect();
            }
            if buffered.len() >= MAX_LINE {
                return;
            }
            let limit = (MAX_LINE - buffered.len()).min(chunk.len());
            let count = tokio::select! {
                () = cancel.cancelled() => return,
                result = read.read(&mut chunk[..limit]) => match result {
                    Ok(0) | Err(_) => return,
                    Ok(count) => count,
                },
            };
            buffered.extend_from_slice(&chunk[..count]);
        };
        let task = dispatch(line);
        tokio::pin!(task);
        let response = loop {
            let limit = (MAX_LINE - buffered.len()).min(chunk.len());
            tokio::select! {
                () = cancel.cancelled() => return,
                result = &mut task => break result,
                // Probe one byte when the queue is full. EOF must still cancel
                // the active request; additional input exceeds the queue bound.
                result = read.read(&mut chunk[..limit.max(1)]) => match result {
                    Ok(0) | Err(_) => return,
                    Ok(_) if limit == 0 => return,
                    Ok(count) => {
                        buffered.extend_from_slice(&chunk[..count]);
                        observed(&buffered);
                    },
                },
            }
        };
        let mut bytes = match serde_json::to_vec(&response) {
            Ok(bytes) => bytes,
            Err(_) => return,
        };
        bytes.push(b'\n');
        tokio::select! {
            () = cancel.cancelled() => return,
            result = write.write_all(&bytes) => if result.is_err() { return; },
        }
    }
}

async fn request(
    line: &[u8],
    token: &str,
    state: &ServeState,
    cancel: &CancellationToken,
) -> Value {
    let parsed: Value = match serde_json::from_slice(line) {
        Ok(value) => value,
        Err(_) => return json!({"ok": false, "error": "invalid request"}),
    };
    let supplied = parsed.get("token").and_then(Value::as_str).unwrap_or("");
    if !same_token(supplied.as_bytes(), token.as_bytes()) {
        return json!({"ok": false, "error": "unauthorized"});
    }
    let op = parsed.get("op").and_then(Value::as_str).unwrap_or("");
    if !matches!(
        op,
        "instance.reload"
            | "instance.run"
            | "instance.executions"
            | "instance.cancel"
            | "environment.status"
            | "environment.reload"
    ) {
        return json!({"ok": false, "error": "unknown operation"});
    }
    match crate::composition::instances::handle_control(
        op,
        parsed.get("args").unwrap_or(&Value::Null),
        state,
        cancel,
    )
    .await
    {
        Ok(result) => json!({"ok": true, "result": result}),
        Err(error) => json!({"ok": false, "error": error}),
    }
}

fn same_token(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncBufReadExt, BufReader};

    #[tokio::test]
    async fn retains_partial_pipelined_request_when_first_finishes() {
        let (server, mut client) = UnixStream::pair().unwrap();
        let cancel = CancellationToken::new();
        let (release, receiver) = tokio::sync::oneshot::channel();
        let (started, started_receiver) = tokio::sync::oneshot::channel();
        let (observed, observed_receiver) = tokio::sync::oneshot::channel();
        let mut receiver = Some(receiver);
        let mut started = Some(started);
        let mut observed = Some(observed);
        let task = tokio::spawn(async move {
            connection_observed(
                server,
                &cancel,
                |line| {
                    let receiver = receiver.take();
                    if let Some(started) = started.take() {
                        let _ = started.send(());
                    }
                    async move {
                        if let Some(receiver) = receiver {
                            let _ = receiver.await;
                        }
                        json!(String::from_utf8(line).unwrap().trim())
                    }
                },
                |buffered| {
                    if buffered == b"sec"
                        && let Some(observed) = observed.take()
                    {
                        let _ = observed.send(());
                    }
                },
            )
            .await;
        });
        client.write_all(b"first\n").await.unwrap();
        started_receiver.await.unwrap();
        client.write_all(b"sec").await.unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(2), observed_receiver)
            .await
            .expect("server did not buffer the pipelined bytes")
            .unwrap();
        release.send(()).unwrap();
        let (read, mut write) = client.into_split();
        let mut read = BufReader::new(read);
        let mut line = String::new();
        read.read_line(&mut line).await.unwrap();
        assert_eq!(line, "\"first\"\n");
        write.write_all(b"ond\n").await.unwrap();
        line.clear();
        tokio::time::timeout(std::time::Duration::from_secs(2), read.read_line(&mut line))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(line, "\"second\"\n");
        drop(write);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn disconnect_cancels_running_request_after_pipelined_bytes() {
        let (server, mut client) = UnixStream::pair().unwrap();
        let cancel = CancellationToken::new();
        let (started, receiver) = tokio::sync::oneshot::channel();
        let mut started = Some(started);
        let task = tokio::spawn(async move {
            connection(server, &cancel, |_| {
                let started = started.take();
                async move {
                    if let Some(started) = started {
                        let _ = started.send(());
                    }
                    std::future::pending::<Value>().await
                }
            })
            .await;
        });
        client.write_all(b"first\nsecond\n").await.unwrap();
        receiver.await.unwrap();
        drop(client);
        tokio::time::timeout(std::time::Duration::from_secs(2), task)
            .await
            .expect("connection did not observe EOF")
            .unwrap();
    }

    #[tokio::test]
    async fn disconnect_cancels_running_request_with_full_pipeline_buffer() {
        let (server, mut client) = UnixStream::pair().unwrap();
        let cancel = CancellationToken::new();
        let (started, receiver) = tokio::sync::oneshot::channel();
        let mut started = Some(started);
        let task = tokio::spawn(async move {
            connection(server, &cancel, |_| {
                let started = started.take();
                async move {
                    if let Some(started) = started {
                        let _ = started.send(());
                    }
                    std::future::pending::<Value>().await
                }
            })
            .await;
        });
        client.write_all(b"first\n").await.unwrap();
        receiver.await.unwrap();
        let mut next = vec![b'x'; MAX_LINE];
        *next.last_mut().unwrap() = b'\n';
        client.write_all(&next).await.unwrap();
        drop(client);
        tokio::time::timeout(std::time::Duration::from_secs(2), task)
            .await
            .expect("connection did not observe EOF with a full buffer")
            .unwrap();
    }
}
