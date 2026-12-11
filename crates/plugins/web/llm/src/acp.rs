use noko_acp::{
    client::{Client, ClientHandler},
    transport::StreamTransport,
};
use noko_procrun::{CommandSpec, SystemProcessRunner};
use serde_json::{Value, json};
use std::{
    error::Error,
    path::Path,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::io::AsyncReadExt;
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Updates(Mutex<(String, bool)>);
impl ClientHandler for Updates {
    fn on_session_update_v1<'a>(
        &'a self,
        update: &'a Value,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            if update
                .pointer("/update/sessionUpdate")
                .and_then(Value::as_str)
                == Some("agent_message_chunk")
                && let Some(chunk) = update
                    .pointer("/update/content/text")
                    .and_then(Value::as_str)
                && let Ok(mut state) = self.0.lock()
            {
                if state.0.len().saturating_add(chunk.len()) <= 8 * 1024 * 1024 {
                    state.0.push_str(chunk);
                } else {
                    state.1 = true;
                }
            }
        })
    }
}
fn protocol_error(e: impl std::fmt::Debug) -> std::io::Error {
    std::io::Error::other(format!("ACP protocol error: {e:?}"))
}

/// Run one ACP prompt in an owned subprocess with explicit environment.
pub async fn run(
    path: &Path,
    args: &[String],
    environment: &[(String, String)],
    cwd: &Path,
    prompt: &str,
    cancel: CancellationToken,
) -> Result<Value, Box<dyn Error + Send + Sync>> {
    run_with_model(path, args, environment, cwd, prompt, None, cancel).await
}

/// Run an ACP prompt with an optional session model.
pub async fn run_with_model(
    path: &Path,
    args: &[String],
    environment: &[(String, String)],
    cwd: &Path,
    prompt: &str,
    model: Option<&str>,
    cancel: CancellationToken,
) -> Result<Value, Box<dyn Error + Send + Sync>> {
    run_with_model_timeout(
        path,
        args,
        environment,
        cwd,
        prompt,
        model,
        cancel,
        Duration::from_secs(120),
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn run_with_model_timeout(
    path: &Path,
    args: &[String],
    environment: &[(String, String)],
    cwd: &Path,
    prompt: &str,
    model: Option<&str>,
    cancel: CancellationToken,
    deadline: Duration,
) -> Result<Value, Box<dyn Error + Send + Sync>> {
    let mut spec = CommandSpec::new(path);
    spec.args = args.to_vec();
    spec.env = environment.to_vec();
    spec.inherit_env = false;
    let mut child = SystemProcessRunner.spawn_interactive(spec)?;
    let stderr = child.take_stderr();
    let stderr_worker = tokio::spawn(async move {
        if let Some(mut stream) = stderr {
            let _ = tokio::io::copy(&mut stream, &mut tokio::io::sink()).await;
        }
    });
    let stdout = child
        .take_stdout()
        .ok_or_else(|| std::io::Error::other("ACP stdout unavailable"))?;
    let (writer, mut reader) = tokio::io::duplex(64 * 1024);
    let stop = CancellationToken::new();
    let cleanup = stop.clone();
    let worker = tokio::spawn(async move {
        let mut buffer = [0; 8192];
        loop {
            let count = tokio::select! { () = cleanup.cancelled() => break, result = reader.read(&mut buffer) => match result { Ok(0) | Err(_) => break, Ok(n) => n } };
            let written = tokio::select! { () = cleanup.cancelled() => break, result = child.write_stdin(&buffer[..count]) => result };
            if written.is_err() {
                break;
            }
        }
        child.shutdown(Duration::from_secs(1)).await
    });
    let updates = Arc::new(Updates::default());
    let client = Client::new(
        Arc::new(StreamTransport::new(stdout, writer, 8 * 1024 * 1024)),
        updates.clone(),
    );
    let result = tokio::time::timeout(deadline, async {
        client
            .negotiate(
                &cancel,
                json!({"protocolVersion":1,"clientCapabilities":{}}),
                None,
            )
            .await
            .map_err(protocol_error)?;
        let cwd = cwd
            .to_str()
            .ok_or_else(|| std::io::Error::other("invalid working directory"))?;
        let session = client
            .connection()
            .call(&cancel, "session/new", json!({"cwd":cwd,"mcpServers":[]}))
            .await
            .map_err(protocol_error)?;
        let id = session
            .get("sessionId")
            .and_then(Value::as_str)
            .ok_or_else(|| std::io::Error::other("missing ACP session ID"))?;
        if let Some(model) = model {
            client
                .connection()
                .call(
                    &cancel,
                    "session/set_model",
                    json!({"sessionId":id,"modelId":model}),
                )
                .await
                .map_err(protocol_error)?;
        }
        client
            .connection()
            .call(
                &cancel,
                "session/prompt",
                json!({"sessionId":id,"prompt":[{"type":"text","text":prompt}]}),
            )
            .await
            .map_err(protocol_error)?;
        let text = updates
            .0
            .lock()
            .map_err(|_| std::io::Error::other("ACP update lock poisoned"))?;
        if text.1 {
            return Err(std::io::Error::other("ACP response exceeded limit"));
        }
        crate::extract_json_payload(&text.0).ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::InvalidData, "ACP returned no JSON")
        })
    })
    .await
    .unwrap_or_else(|_| {
        Err(std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "ACP request timed out",
        ))
    });
    client.close().await;
    stop.cancel();
    worker.await.map_err(protocol_error)??;
    stderr_worker.await.map_err(protocol_error)?;
    Ok(result?)
}

#[cfg(all(test, unix))]
mod deadline_tests {
    use super::*;

    #[tokio::test]
    async fn acp_deadline_stops_unresponsive_child() {
        let start = std::time::Instant::now();
        let error = run_with_model_timeout(
            Path::new("/bin/sleep"),
            &["5".into()],
            &[],
            Path::new("/"),
            "prompt",
            None,
            CancellationToken::new(),
            Duration::from_millis(50),
        )
        .await
        .unwrap_err();
        assert!(error.to_string().contains("timed out"));
        assert!(start.elapsed() < Duration::from_secs(3));
    }
}
