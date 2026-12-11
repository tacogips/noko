//! Running shell and ACP handoff against a synthetic host and in-process agent.
use crossterm::event::{Event, KeyCode, KeyEvent, KeyModifiers};
use noko_acp::{
    client::ClientHandler,
    in_process::InProcess,
    server::{AgentFuture, Server, V1Agent},
    wire::AcpError,
};
use noko_tui::{
    app::App,
    bridge::{HostCommand, HostEvent, channel},
    delegator::{CanonicalTurn, Delegator, HarnessId, SandboxCaps, acp::AcpTransport},
};
use ratatui::{Terminal, backend::TestBackend};
use serde_json::{Value, json};
use std::{
    path::PathBuf,
    sync::{Arc, Mutex, mpsc},
    thread,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Handler;
impl ClientHandler for Handler {}
#[derive(Default)]
struct Agent(Mutex<Vec<(String, Value)>>);
impl V1Agent for Agent {
    fn initialize(&self, _: Value) -> AgentFuture<'_, Result<Value, AcpError>> {
        Box::pin(async { Ok(json!({"agentCapabilities": {}})) })
    }
    fn request<'a>(
        &'a self,
        _: CancellationToken,
        method: &'a str,
        params: Value,
    ) -> AgentFuture<'a, Result<Value, AcpError>> {
        self.0.lock().unwrap().push((method.to_owned(), params));
        Box::pin(async move {
            if method == "session/new" {
                Ok(json!({"sessionId": "synthetic-session"}))
            } else {
                Ok(json!({"stopReason": "end_turn"}))
            }
        })
    }
}

#[tokio::test]
async fn running_app_and_mock_host_can_handoff_drone_reference_over_acp() {
    let (ui, mut host) = channel();
    let (input, rx) = mpsc::channel();
    let (done, finished) = mpsc::channel();
    let app = thread::spawn(move || {
        let terminal = Terminal::new(TestBackend::new(80, 24)).unwrap();
        done.send(App::new(ui).run_with_events(terminal, rx))
            .unwrap();
    });
    input
        .send(Ok(Event::Key(KeyEvent::new(
            KeyCode::Char('r'),
            KeyModifiers::NONE,
        ))))
        .unwrap();
    let command = tokio::time::timeout(Duration::from_secs(2), host.commands.recv())
        .await
        .unwrap();
    assert_eq!(command, Some(HostCommand::Refresh));
    host.events.send_replace(HostEvent::Ready);

    let agent = Arc::new(Agent::default());
    let pair = InProcess::new(
        Arc::new(Server::new(Some(agent.clone()), None)),
        Arc::new(Handler),
        8,
        None,
    );
    let cancel = CancellationToken::new();
    pair.client
        .negotiate(
            &cancel,
            json!({"protocolVersion":2}),
            Some(json!({"protocolVersion":1})),
        )
        .await
        .unwrap();
    let client = Arc::new(pair.client);
    let caps = SandboxCaps::default();
    let mut transport = AcpTransport::new(PathBuf::from("/tmp"), cancel);
    transport
        .register(HarnessId::Codex, client.clone(), caps)
        .unwrap();
    let redactor = noko_redact::Redactor::new();
    let mut delegator = Delegator::new(HarnessId::Codex, 1, caps, caps);
    delegator.begin_turn().unwrap();
    delegator
        .finish_turn(
            CanonicalTurn::DroneOutputRef("00000000-0000-0000-0000-000000000042".parse().unwrap()),
            &redactor,
        )
        .unwrap();
    delegator
        .switch(HarnessId::Codex, caps, &redactor, &mut transport)
        .await
        .unwrap();
    {
        let calls = agent.0.lock().unwrap();
        assert_eq!(calls[0].0, "session/new");
        assert_eq!(calls[1].0, "session/prompt");
        assert_eq!(calls[1].1["sessionId"], "synthetic-session");
        assert_eq!(
            calls[1].1["prompt"][0]["text"],
            "[drone output reference 00000000-0000-0000-0000-000000000042]"
        );
    }
    input
        .send(Ok(Event::Key(KeyEvent::new(
            KeyCode::Char('q'),
            KeyModifiers::NONE,
        ))))
        .unwrap();
    finished
        .recv_timeout(Duration::from_secs(2))
        .unwrap()
        .unwrap();
    app.join().unwrap();
    client.close().await;
    pair.agent.conn.close().await;
}
