use super::*;
use noko_acp::client::V2TurnTracker;
use noko_ai_agents::{
    core::{AgentEvent, TurnInput},
    executor::{BoxFuture, ClientHandle, EventSink, Executor, Session},
};

#[derive(Clone, Copy)]
enum Outcome {
    Protocol,
    CodexTransport,
    Invalid,
    CancelledResult,
    CancelledThenOk,
    CancelledThenError,
    Complete,
    Limited,
}

struct TestExecutor(Outcome);
struct TestSession(Outcome);
impl Executor for TestExecutor {
    fn open_session(
        &self,
        _: SessionConfig,
        _: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move { Ok(Box::new(TestSession(self.0)) as Box<dyn Session>) })
    }
}
impl Session for TestSession {
    fn prompt<'a>(
        &'a mut self,
        cancel: CancellationToken,
        _: TurnInput,
        sink: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            sink.emit(AgentEvent::ToolCall {
                id: "tool".into(),
                title: "tool".into(),
                kind: None,
                status: Some("pending".into()),
                location: None,
                input: None,
                output: None,
            })
            .await?;
            match self.0 {
                Outcome::Protocol => {
                    return Err(AgentError::Protocol {
                        code: -32010,
                        message: "protocol failure".into(),
                    });
                }
                Outcome::CodexTransport => {
                    return Err(AgentError::Codex(CodexError::Transport(
                        "transport failure".into(),
                    )));
                }
                Outcome::Invalid => return Err(AgentError::InvalidParams("invalid input".into())),
                Outcome::CancelledThenOk | Outcome::CancelledThenError => cancel.cancelled().await,
                Outcome::CancelledResult | Outcome::Complete | Outcome::Limited => {}
            }
            if matches!(self.0, Outcome::CancelledThenError) {
                return Err(AgentError::Transport {
                    code: -32010,
                    message: "aborted".into(),
                    unknown_outcome: false,
                });
            }
            Ok(TurnResult {
                result_text: "done".into(),
                vendor_session_id: None,
                usage: None,
                stop_reason: if matches!(self.0, Outcome::CancelledResult) {
                    "cancelled"
                } else if matches!(self.0, Outcome::Limited) {
                    "max_tokens"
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
        Box::pin(async { Ok(()) })
    }
}

async fn exercise(
    outcome: Outcome,
    version: u32,
) -> (Vec<serde_json::Value>, Option<noko_acp::wire::AcpError>) {
    let host = Host::new(
        Arc::new(TestExecutor(outcome)),
        Arc::new(Handler),
        HostOptions {
            env: EnvMap::new(),
            agent_config: AgentConfig {
                default_vendor: Vendor::Codex,
                default_config: config(),
                permission_cancel_grace: Duration::from_millis(30),
            },
            pipe_capacity: 32,
            clock: Arc::new(SystemClock),
            decorator: None,
        },
    );
    let cancel = CancellationToken::new();
    host.client()
        .negotiate(&cancel, json!({"protocolVersion":version}), None)
        .await
        .unwrap();
    let session = host
        .client()
        .connection()
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp","mcpServers":[]}),
        )
        .await
        .unwrap();
    let id = session["sessionId"].as_str().unwrap();
    let mut updates = host.client().updates().subscribe(id).await;
    let call = host
        .client()
        .connection()
        .call(
            &cancel,
            "session/prompt",
            json!({"sessionId":id,"prompt":"test"}),
        )
        .await;
    let mut tracker = V2TurnTracker::default();
    tracker.accept();
    let mut frames = Vec::new();
    if version == 2 {
        call.unwrap();
        loop {
            let frame = tokio::time::timeout(Duration::from_secs(2), updates.recv())
                .await
                .unwrap()
                .unwrap();
            let update = &frame["update"];
            if update["sessionUpdate"] == "tool_call_update"
                && update["status"] == "pending"
                && matches!(
                    outcome,
                    Outcome::CancelledThenOk | Outcome::CancelledThenError
                )
            {
                host.client()
                    .connection()
                    .notify("session/cancel", json!({"sessionId":id}))
                    .unwrap();
            }
            if update["sessionUpdate"] == "state_update" {
                tracker.observe(update["state"].as_str().unwrap(), update.clone());
            }
            frames.push(update.clone());
            if tracker.is_finished() {
                break;
            }
        }
        assert_eq!(tracker.final_idle(), frames.last());
        host.close(Duration::from_secs(2)).await.unwrap();
        (frames, None)
    } else {
        let error = call.err();
        host.close(Duration::from_secs(2)).await.unwrap();
        (frames, error)
    }
}

#[tokio::test]
async fn v2_outcomes_settle_pending_tools_before_idle() {
    for (outcome, stop, status, code) in [
        (Outcome::Protocol, "error", "failed", Some(-32010)),
        (Outcome::CodexTransport, "error", "failed", Some(-32012)),
        (Outcome::Invalid, "error", "failed", Some(-32602)),
        (Outcome::CancelledResult, "cancelled", "failed", None),
        (Outcome::CancelledThenOk, "cancelled", "failed", None),
        (Outcome::CancelledThenError, "cancelled", "failed", None),
        (Outcome::Complete, "end_turn", "completed", None),
        (Outcome::Limited, "max_tokens", "failed", None),
    ] {
        let (frames, _) = exercise(outcome, 2).await;
        let idle = frames.last().unwrap();
        assert_eq!(idle["stopReason"], stop);
        let settled = frames
            .iter()
            .position(|f| f["sessionUpdate"] == "tool_call_update" && f["status"] == status)
            .expect("missing settlement");
        assert!(settled < frames.len() - 1);
        if let Some(code) = code {
            assert_eq!(idle["error"]["code"], code);
            assert!(idle.get("_meta").is_none());
        } else {
            assert!(idle.get("error").is_none());
            assert_eq!(
                idle.get("_meta").is_some(),
                stop == "end_turn" || stop == "max_tokens"
            );
            if let Some(meta) = idle.get("_meta") {
                let keys: Vec<_> = meta.as_object().unwrap().keys().collect();
                assert_eq!(keys, ["io.github.tacogips/noko"]);
                assert_eq!(meta["io.github.tacogips/noko"]["resultText"], "done");
            }
        }
    }
}

#[tokio::test]
async fn v1_protocol_error_remains_rpc_error() {
    let (_, error) = exercise(Outcome::Protocol, 1).await;
    assert_eq!(error.unwrap().code, -32010);
}

#[tokio::test]
async fn v1_success_and_cancelled_result_keep_rpc_stop_reason() {
    for (outcome, expected) in [
        (Outcome::Complete, "end_turn"),
        (Outcome::CancelledResult, "cancelled"),
    ] {
        let host = Host::new(
            Arc::new(TestExecutor(outcome)),
            Arc::new(Handler),
            HostOptions {
                env: EnvMap::new(),
                agent_config: AgentConfig {
                    default_vendor: Vendor::Codex,
                    default_config: config(),
                    permission_cancel_grace: Duration::from_millis(30),
                },
                pipe_capacity: 32,
                clock: Arc::new(SystemClock),
                decorator: None,
            },
        );
        let cancel = CancellationToken::new();
        host.client()
            .negotiate(&cancel, json!({"protocolVersion":1}), None)
            .await
            .unwrap();
        let conn = host.client().connection();
        let session = conn
            .call(
                &cancel,
                "session/new",
                json!({"cwd":"/tmp","mcpServers":[]}),
            )
            .await
            .unwrap();
        let result = conn
            .call(
                &cancel,
                "session/prompt",
                json!({"sessionId":session["sessionId"],"prompt":"test"}),
            )
            .await
            .unwrap();
        assert_eq!(result["stopReason"], expected);
        let keys: Vec<_> = result["_meta"].as_object().unwrap().keys().collect();
        assert_eq!(keys, ["noko"]);
        assert_eq!(result["_meta"]["noko"]["resultText"], "done");
        host.close(Duration::from_secs(2)).await.unwrap();
    }
}
