use std::sync::{Arc, Mutex};

use noko_ai_agents::{
    cli::{CliIo, run_with_executor},
    core::{AgentError, EnvMap, SessionConfig, TurnInput, TurnResult},
    driver::httpturn::HttpxTransport,
    executor::{BoxFuture, ClientHandle, EventSink, Executor, Session},
};
use tokio::io::AsyncReadExt;
use tokio_util::sync::CancellationToken;

struct TestExecutor {
    inputs: Arc<Mutex<Vec<TurnInput>>>,
    fail: bool,
}
struct TestSession {
    inputs: Arc<Mutex<Vec<TurnInput>>>,
    fail: bool,
}
impl Executor for TestExecutor {
    fn open_session(
        &self,
        _: SessionConfig,
        _: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move {
            Ok(Box::new(TestSession {
                inputs: self.inputs.clone(),
                fail: self.fail,
            }) as Box<dyn Session>)
        })
    }
}
impl Session for TestSession {
    fn prompt<'a>(
        &'a mut self,
        _: CancellationToken,
        input: TurnInput,
        _: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            self.inputs.lock().unwrap().push(input);
            if self.fail {
                return Err(AgentError::Protocol {
                    code: -32010,
                    message: "test failure".into(),
                });
            }
            Ok(TurnResult {
                result_text: "done".into(),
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

async fn exercise(
    args: &[&str],
    stdin: &[u8],
    fail: bool,
) -> (i32, String, String, Vec<TurnInput>) {
    let inputs = Arc::new(Mutex::new(Vec::new()));
    let executor = Arc::new(TestExecutor {
        inputs: inputs.clone(),
        fail,
    });
    let (mut out_read, out_write) = tokio::io::duplex(1024 * 1024);
    let (mut err_read, err_write) = tokio::io::duplex(1024 * 1024);
    let io = CliIo {
        stdin: Box::new(std::io::Cursor::new(stdin.to_vec())),
        stdout: Box::new(out_write),
        stderr: Box::new(err_write),
    };
    let code = tokio::time::timeout(
        std::time::Duration::from_secs(15),
        run_with_executor(
            args.iter().map(|s| (*s).into()).collect(),
            EnvMap::new(),
            io,
            CancellationToken::new(),
            executor,
            Arc::new(HttpxTransport::new()),
            Arc::new(noko_clock::SystemClock),
        ),
    )
    .await
    .expect("CLI must finish");
    let mut out = String::new();
    let mut err = String::new();
    out_read.read_to_string(&mut out).await.unwrap();
    err_read.read_to_string(&mut err).await.unwrap();
    let recorded = inputs.lock().unwrap().clone();
    (code, out, err, recorded)
}

#[tokio::test]
async fn permissions_and_agent_conflict_in_either_order_before_session() {
    for args in [
        vec!["client", "--permissions", "ask", "--agent", "/nonexistent"],
        vec!["client", "--agent", "/nonexistent", "--permissions", "ask"],
    ] {
        let (code, _, err, inputs) = exercise(&args, b"", false).await;
        assert_eq!(code, 2);
        assert!(err.contains("UsageError: --permissions cannot be combined with --agent"));
        assert!(inputs.is_empty());
    }
}

#[tokio::test]
async fn prompt_blocks_stdin_takes_precedence_and_utf8_is_validated() {
    let (code, _, _, inputs) = exercise(
        &[
            "client",
            "--prompt",
            "ignored",
            "--image",
            "/ignored",
            "--prompt-blocks",
            "-",
        ],
        br#"[{"type":"text","text":"chosen"}]"#,
        false,
    )
    .await;
    assert_eq!(code, 0);
    assert_eq!(inputs.len(), 1);
    assert_eq!(inputs[0].prompt, "chosen");
    assert!(inputs[0].images.is_empty());
    let (code, _, _, inputs) = exercise(&["client", "--prompt", "-"], &[0xff], false).await;
    assert_eq!(code, 2);
    assert!(inputs.is_empty());
    let (code, _, _, inputs) = exercise(&["client", "--prompt-blocks", "-"], b"[]", false).await;
    assert_eq!(code, 2);
    assert!(inputs.is_empty());
}

#[tokio::test]
async fn v2_embedded_error_is_reported_to_stderr_and_frames_echoed() {
    let (code, out, err, inputs) = exercise(
        &["client", "--acp-version", "2", "--prompt", "hello"],
        b"",
        true,
    )
    .await;
    assert_eq!(code, 1);
    assert_eq!(inputs.len(), 1);
    assert!(
        err.contains("agent error -32010: test failure"),
        "stderr: {err}"
    );
    assert!(!out.contains("agent error -32010"));
    let frames: Vec<serde_json::Value> = out
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert!(
        frames.iter().any(|f| f
            .pointer("/params/update/stopReason")
            .and_then(|v| v.as_str())
            == Some("error")),
        "frames: {frames:?}"
    );
}
