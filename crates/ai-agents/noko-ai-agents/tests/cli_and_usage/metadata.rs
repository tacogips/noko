#![cfg(unix)]
use noko_ai_agents::{
    cli::{CliIo, run_with_executor},
    core::{AgentError, EnvMap, SessionConfig, TurnInput, TurnResult},
    driver::httpturn::HttpxTransport,
    executor::{BoxFuture, ClientHandle, EventSink, Executor, Session},
};
use std::{
    os::unix::fs::PermissionsExt,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::io::AsyncReadExt;
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Recorder(Mutex<Vec<Option<String>>>);
struct RecordedSession;
impl Executor for Recorder {
    fn open_session(
        &self,
        config: SessionConfig,
        _: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        self.0.lock().unwrap().push(config.vendor_session_id);
        Box::pin(async { Ok(Box::new(RecordedSession) as Box<dyn Session>) })
    }
}
impl Session for RecordedSession {
    fn prompt<'a>(
        &'a mut self,
        _: CancellationToken,
        _: TurnInput,
        _: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async {
            Ok(TurnResult {
                result_text: "ok".into(),
                vendor_session_id: None,
                usage: None,
                stop_reason: "end_turn".into(),
            })
        })
    }
    fn interrupt(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
    fn vendor_session_id(&self) -> Option<&str> {
        None
    }
    fn close(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
}
async fn invoke(
    args: Vec<String>,
    env: EnvMap,
    cancel: CancellationToken,
    executor: Arc<Recorder>,
) -> (i32, String, String) {
    let (mut out_read, out_write) = tokio::io::duplex(1024 * 1024);
    let (mut err_read, err_write) = tokio::io::duplex(1024 * 1024);
    let io = CliIo {
        stdin: Box::new(tokio::io::empty()),
        stdout: Box::new(out_write),
        stderr: Box::new(err_write),
    };
    let code = tokio::time::timeout(
        Duration::from_secs(45),
        run_with_executor(
            args,
            env,
            io,
            cancel,
            executor,
            Arc::new(HttpxTransport::new()),
            Arc::new(noko_clock::SystemClock),
        ),
    )
    .await
    .expect("bounded CLI execution");
    let mut out = String::new();
    let mut err = String::new();
    out_read.read_to_string(&mut out).await.unwrap();
    err_read.read_to_string(&mut err).await.unwrap();
    (code, out, err)
}
fn args(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| (*s).into()).collect()
}
fn script(body: &str) -> (tempfile::TempDir, String) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("agent");
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = path.to_string_lossy().into_owned();
    (dir, path)
}
#[tokio::test]
async fn embedded_resume_is_delivered_under_negotiated_metadata_key() {
    for version in ["1", "2"] {
        let executor = Arc::new(Recorder::default());
        let (code, _, err) = invoke(
            args(&[
                "client",
                "--acp-version",
                version,
                "--session-id",
                "saved-id",
                "--prompt",
                "hello",
            ]),
            EnvMap::new(),
            CancellationToken::new(),
            executor.clone(),
        )
        .await;
        assert_eq!(code, 0, "{err}");
        assert_eq!(*executor.0.lock().unwrap(), vec![Some("saved-id".into())]);
    }
}
#[tokio::test]
async fn external_v1_fallback_suppresses_resume_metadata_and_echoes_frames() {
    let (dir, executable) = script(
        r#"
IFS= read -r first
case "$first" in *'"protocolVersion":2'*) ;; *) exit 2;; esac
printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":1}}'
IFS= read -r second
case "$second" in *'"protocolVersion":1'*) ;; *) exit 3;; esac
printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
IFS= read -r session
printf '%s' "$session" > "$MARKER"
printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s"}}'
IFS= read -r prompt
printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
while IFS= read -r line; do :; done
"#,
    );
    let marker = dir.path().join("session");
    let mut env = EnvMap::new();
    env.insert("MARKER".into(), marker.to_string_lossy().into_owned());
    let (code, out, err) = invoke(
        args(&[
            "client",
            "--agent",
            &executable,
            "--acp-version",
            "2",
            "--session-id",
            "secret-id",
            "--prompt",
            "hello",
        ]),
        env,
        CancellationToken::new(),
        Arc::new(Recorder::default()),
    )
    .await;
    assert_eq!(code, 0, "{err}");
    let request: serde_json::Value =
        serde_json::from_slice(&std::fs::read(marker).unwrap()).unwrap();
    assert_eq!(request["method"], "session/new");
    assert!(request.pointer("/params/_meta").is_none());
    assert_eq!(
        out,
        concat!(
            "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":1}}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s\"}}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"end_turn\"}}\n",
        )
    );
}
#[tokio::test]
async fn cancellation_reaps_silent_external_peer() {
    let (dir, executable) = script(
        r#"
printf '%s' "$$" > "$MARKER"
IFS= read -r request
while IFS= read -r line; do :; done
"#,
    );
    let marker = dir.path().join("ready");
    let mut env = EnvMap::new();
    env.insert("MARKER".into(), marker.to_string_lossy().into_owned());
    let cancel = CancellationToken::new();
    let task_cancel = cancel.clone();
    let task = tokio::spawn(async move {
        invoke(
            args(&["client", "--agent", &executable, "--prompt", "hello"]),
            env,
            task_cancel,
            Arc::new(Recorder::default()),
        )
        .await
    });
    let pid = tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            if let Ok(value) = std::fs::read_to_string(&marker)
                && value.trim().parse::<u32>().is_ok()
            {
                break value;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("peer did not start");
    cancel.cancel();
    let (code, _, _) = tokio::time::timeout(Duration::from_secs(12), task)
        .await
        .expect("cancelled peer teardown must be bounded")
        .unwrap();
    assert_eq!(code, 1);
    assert!(
        !std::process::Command::new("/bin/kill")
            .args(["-0", pid.trim()])
            .status()
            .unwrap()
            .success()
    );
}

async fn v2_eof_peer(idle: bool) -> (i32, String, String) {
    let end = if idle {
        r#"printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}'
exit 0"#
    } else {
        "exit 1"
    };
    let body = format!(
        r#"
IFS= read -r initialize
printf '%s\n' '{{"jsonrpc":"2.0","id":0,"result":{{"protocolVersion":2}}}}'
IFS= read -r session
printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"sessionId":"s1"}}}}'
IFS= read -r prompt
printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"messageId":"m1"}}}}'
printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"s1","update":{{"sessionUpdate":"state_update","state":"running"}}}}}}'
{end}
"#
    );
    let (_dir, executable) = script(&body);
    tokio::time::timeout(
        Duration::from_secs(5),
        invoke(
            args(&[
                "client",
                "--acp-version",
                "2",
                "--agent",
                &executable,
                "--prompt",
                "hello",
            ]),
            EnvMap::new(),
            CancellationToken::new(),
            Arc::new(Recorder::default()),
        ),
    )
    .await
    .expect("v2 peer EOF must not hang the CLI")
}

#[tokio::test]
async fn external_v2_premature_eof_exits_nonzero_without_hanging() {
    let (code, out, err) = v2_eof_peer(false).await;
    assert_eq!(code, 1, "{err}");
    assert!(out.contains("\"state\":\"running\""));
    assert!(!out.contains("\"state\":\"idle\""));
}

#[tokio::test]
async fn external_v2_idle_then_immediate_eof_exits_zero() {
    let (code, out, err) = v2_eof_peer(true).await;
    assert_eq!(code, 0, "{err}");
    assert_eq!(
        out,
        concat!(
            "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":2}}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"sessionId\":\"s1\"}}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"messageId\":\"m1\"}}\n",
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"state_update\",\"state\":\"running\"}}}\n",
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"state_update\",\"state\":\"idle\",\"stopReason\":\"end_turn\"}}}\n",
        )
    );
}
