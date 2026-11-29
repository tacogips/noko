use noko_ai_agents::{
    cli::{CliIo, run_with_executor},
    core::{AgentError, CodexError, EnvMap, HomeKeptReason, SessionConfig, TurnInput, TurnResult},
    driver::httpturn::HttpxTransport,
    executor::{BoxFuture, ClientHandle, EventSink, Executor, Session},
};
use proptest::prelude::*;
use std::sync::{Arc, Mutex};
use tokio::io::AsyncReadExt;
use tokio_util::sync::CancellationToken;

#[derive(Clone, Copy)]
enum Behavior {
    Normal,
    Cancelled,
    Kept,
}
struct Capture {
    inputs: Arc<Mutex<Vec<TurnInput>>>,
    configs: Arc<Mutex<Vec<SessionConfig>>>,
    behavior: Behavior,
}
impl Executor for Capture {
    fn open_session(
        &self,
        config: SessionConfig,
        _: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move {
            self.configs.lock().unwrap().push(config);
            Ok(Box::new(Capture {
                inputs: self.inputs.clone(),
                configs: self.configs.clone(),
                behavior: self.behavior,
            }) as Box<dyn Session>)
        })
    }
}
impl Session for Capture {
    fn prompt<'a>(
        &'a mut self,
        _: CancellationToken,
        input: TurnInput,
        _: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            self.inputs.lock().unwrap().push(input);
            Ok(TurnResult {
                result_text: String::new(),
                vendor_session_id: None,
                usage: None,
                stop_reason: if matches!(self.behavior, Behavior::Cancelled) {
                    "cancelled"
                } else {
                    "end_turn"
                }
                .into(),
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
        Box::pin(async move {
            if matches!(self.behavior, Behavior::Kept) {
                Err(CodexError::HomeKept {
                    dir: "/tmp/retained-test-home".into(),
                    reason: HomeKeptReason::DestinationConflict,
                }
                .into())
            } else {
                Ok(())
            }
        })
    }
}
async fn exercise(
    args: Vec<String>,
    stdin: &[u8],
    behavior: Behavior,
) -> (i32, String, String, Vec<TurnInput>, Vec<SessionConfig>) {
    let inputs = Arc::new(Mutex::new(Vec::new()));
    let configs = Arc::new(Mutex::new(Vec::new()));
    let (mut out_r, out_w) = tokio::io::duplex(1024 * 1024);
    let (mut err_r, err_w) = tokio::io::duplex(1024 * 1024);
    let io = CliIo {
        stdin: Box::new(std::io::Cursor::new(stdin.to_vec())),
        stdout: Box::new(out_w),
        stderr: Box::new(err_w),
    };
    let code = tokio::time::timeout(
        std::time::Duration::from_secs(15),
        run_with_executor(
            args,
            EnvMap::new(),
            io,
            CancellationToken::new(),
            Arc::new(Capture {
                inputs: inputs.clone(),
                configs: configs.clone(),
                behavior,
            }),
            Arc::new(HttpxTransport::new()),
            Arc::new(noko_clock::SystemClock),
        ),
    )
    .await
    .expect("CLI timeout");
    let mut out = String::new();
    let mut err = String::new();
    out_r.read_to_string(&mut out).await.unwrap();
    err_r.read_to_string(&mut err).await.unwrap();
    let inputs = inputs.lock().unwrap().clone();
    let configs = configs.lock().unwrap().clone();
    (code, out, err, inputs, configs)
}
fn args(values: &[&str]) -> Vec<String> {
    values.iter().map(|s| (*s).into()).collect()
}
proptest! {
    #![proptest_config(ProptestConfig::with_cases(16))]
    #[test]
    fn permission_conflict_always_precedes_spawn(reverse in any::<bool>(), prompt in "[a-z]{1,16}") {
        let rt=tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let mut a=if reverse {args(&["client","--agent","/nonexistent","--permissions","ask"])}else{args(&["client","--permissions","ask","--agent","/nonexistent"])};
        a.extend(["--prompt".into(),prompt]);
        let (code,_,err,inputs,_)=rt.block_on(exercise(a,b"",Behavior::Normal));
        prop_assert_eq!(code,2);prop_assert!(err.contains("--permissions cannot be combined with --agent"));prop_assert!(inputs.is_empty());
    }
}
#[tokio::test]
async fn prompt_stdin_and_non_array_blocks() {
    let (code, _, _, inputs, _) = exercise(
        args(&["client", "--prompt", "-"]),
        b"hello stdin",
        Behavior::Normal,
    )
    .await;
    assert_eq!(code, 0);
    assert_eq!(inputs[0].prompt, "hello stdin");
    let (code, _, _, inputs, _) = exercise(
        args(&["client", "--prompt-blocks", "-"]),
        br#"{"type":"text"}"#,
        Behavior::Normal,
    )
    .await;
    assert_eq!(code, 2);
    assert!(inputs.is_empty());
}
#[tokio::test]
async fn cancelled_v2_does_not_render_agent_error() {
    let (code, out, err, _, _) = exercise(
        args(&["client", "--acp-version", "2", "--prompt", "hello"]),
        b"",
        Behavior::Cancelled,
    )
    .await;
    assert_eq!(code, 1);
    assert!(!err.contains("agent error"));
    assert!(out.contains("cancelled"));
}
#[tokio::test]
async fn retained_home_warning_is_written_to_stderr() {
    let (_, out, err, _, _) =
        exercise(args(&["client", "--prompt", "hello"]), b"", Behavior::Kept).await;
    assert!(err.contains("retained-test-home"), "{err}");
    assert!(!out.contains("retained-test-home"));
}
#[tokio::test]
async fn embedded_resume_uses_negotiated_metadata_for_both_versions() {
    for version in ["1", "2"] {
        let (code, _, _, _, configs) = exercise(
            args(&[
                "client",
                "--acp-version",
                version,
                "--prompt",
                "hello",
                "--session-id",
                "vendor-session",
            ]),
            b"",
            Behavior::Normal,
        )
        .await;
        assert_eq!(code, 0);
        assert_eq!(
            configs[0].vendor_session_id.as_deref(),
            Some("vendor-session")
        );
    }
}
#[cfg(unix)]
#[tokio::test]
async fn external_agent_accepts_permission_responder_flag() {
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let executable = dir.path().join("agent");
    std::fs::write(
        &executable,
        r##"#!/bin/sh
IFS= read -r initialize
printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":1}}'
IFS= read -r session
printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"sessionId":"s"}}'
IFS= read -r prompt
printf '%s\n' '{"jsonrpc":"2.0","id":99,"method":"session/request_permission","params":{"options":[{"optionId":"opt-allow","name":"Allow","kind":"allow_once"},{"optionId":"opt-reject","name":"Reject","kind":"reject_once"}]}}'
IFS= read -r response
printf '%s' "$response" > "$1"
printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}'
while IFS= read -r line; do :; done
"##,
    )
    .unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executable = executable.to_str().unwrap();
    for (policy, outcome) in [
        (
            "allow",
            serde_json::json!({"outcome":"selected","optionId":"opt-allow"}),
        ),
        (
            "reject",
            serde_json::json!({"outcome":"selected","optionId":"opt-reject"}),
        ),
        ("cancel", serde_json::json!({"outcome":"cancelled"})),
    ] {
        let marker = dir.path().join(format!("response-{policy}"));
        let (code, _, err, _, configs) = exercise(
            args(&[
                "client",
                "--agent",
                executable,
                "--permission",
                policy,
                "--prompt",
                "hello",
                "--",
                marker.to_str().unwrap(),
            ]),
            b"",
            Behavior::Normal,
        )
        .await;
        assert_eq!(code, 0, "{policy}: {err}");
        assert!(configs.is_empty());
        let response: serde_json::Value =
            serde_json::from_slice(&std::fs::read(marker).unwrap()).unwrap();
        assert_eq!(
            response,
            serde_json::json!({"jsonrpc":"2.0","id":99,"result":{"outcome":outcome}})
        );
    }
}
