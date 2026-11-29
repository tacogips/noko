use noko_ai_agents::{
    cli::{CliIo, run_with_executor},
    core::{AgentError, EnvMap, SessionConfig, TurnInput, TurnResult},
    driver::httpturn::HttpxTransport,
    executor::{BoxFuture, ClientHandle, EventSink, Executor, Session},
};
use std::sync::{Arc, Mutex};
use tokio_util::sync::CancellationToken;

struct Capture(Arc<Mutex<Vec<TurnInput>>>);
impl Executor for Capture {
    fn open_session(
        &self,
        _: SessionConfig,
        _: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move { Ok(Box::new(Capture(self.0.clone())) as Box<dyn Session>) })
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
            self.0.lock().unwrap().push(input);
            Ok(TurnResult {
                result_text: String::new(),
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
async fn exercise(args: Vec<String>, input: &[u8]) -> (i32, Vec<TurnInput>) {
    let captured = Arc::new(Mutex::new(Vec::new()));
    let io = CliIo {
        stdin: Box::new(std::io::Cursor::new(input.to_vec())),
        stdout: Box::new(tokio::io::sink()),
        stderr: Box::new(tokio::io::sink()),
    };
    let code = run_with_executor(
        args,
        EnvMap::new(),
        io,
        CancellationToken::new(),
        Arc::new(Capture(captured.clone())),
        Arc::new(HttpxTransport::new()),
        Arc::new(noko_clock::SystemClock),
    )
    .await;
    let inputs = captured.lock().unwrap().clone();
    (code, inputs)
}
#[tokio::test]
async fn file_image_is_encoded_for_the_agent() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("image.png");
    std::fs::write(&file, b"image bytes").unwrap();
    let (code, inputs) = exercise(
        vec![
            "client".into(),
            "--prompt".into(),
            "hello".into(),
            "--image".into(),
            file.to_string_lossy().into_owned(),
        ],
        b"",
    )
    .await;
    assert_eq!(code, 0);
    assert_eq!(inputs.len(), 1);
    assert_eq!(inputs[0].images[0].mime_type, "image/png");
    assert_eq!(
        inputs[0].images[0].data_base64.as_deref(),
        Some("aW1hZ2UgYnl0ZXM=")
    );
}
#[tokio::test]
async fn blocks_override_images_and_reject_invalid_values() {
    let args = vec![
        "client".into(),
        "--prompt-blocks".into(),
        "-".into(),
        "--image".into(),
        "/nonexistent.png".into(),
    ];
    let (code, inputs) = exercise(args.clone(), br#"[{"type":"text","text":"chosen"}]"#).await;
    assert_eq!(code, 0);
    assert_eq!(inputs[0].prompt, "chosen");
    assert!(inputs[0].images.is_empty());
    for input in [
        br#"[42]"#.as_slice(),
        br#"[{"type":"image","mimeType":"image/png"}]"#.as_slice(),
    ] {
        let (code, inputs) = exercise(args.clone(), input).await;
        assert_eq!(code, 2);
        assert!(inputs.is_empty());
    }
}
