use super::*;
use noko_ai_agents::driver::acp_external::handoff::{HandoffError, HandoffQueue, HandoffRegistrar};

#[derive(Default)]
struct Registrar(Mutex<Option<HandoffQueue>>);

impl HandoffRegistrar for Registrar {
    fn register<'a>(
        &'a self,
        _: &'a str,
        _: AcpBackend,
        queue: HandoffQueue,
    ) -> BoxFuture<'a, Result<Box<dyn Send + Sync>, AgentError>> {
        *self.0.lock().unwrap() = Some(queue);
        Box::pin(async { Ok(Box::new(()) as Box<dyn Send + Sync>) })
    }
}

#[tokio::test]
async fn oversized_handoff_is_not_injected_and_prompt_completes() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("fake-agent");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new': result = {'sessionId': 'test'}
    elif method == 'session/prompt':
        assert msg['params']['prompt'] == [{'type':'text','text':'ordinary prompt'}]
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'completed'}}}}), flush=True)
        result = {'stopReason':'end_turn'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let registrar = Arc::new(Registrar::default());
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Cursor,
        launcher,
        dir.path().to_path_buf(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap()
    .with_handoff_registrar(registrar.clone());
    let mut session = executor
        .open_session(config(Vendor::CursorAcp), Arc::new(Client))
        .await
        .unwrap();
    let queue = registrar.0.lock().unwrap().clone().unwrap();
    let delivery = tokio::spawn(async move { queue.deliver("x".repeat(4 * 1024 * 1024)).await });
    tokio::task::yield_now().await;
    let result = session
        .prompt(
            CancellationToken::new(),
            TurnInput {
                prompt: "ordinary prompt".into(),
                images: vec![],
                output_schema: None,
                model_override: None,
                effort_override: None,
            },
            &Sink::default(),
        )
        .await
        .unwrap();
    assert_eq!(result.result_text, "completed");
    assert_eq!(delivery.await.unwrap(), Err(HandoffError::TooLarge));
    session.close().await.unwrap();
}
