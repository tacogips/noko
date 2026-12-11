//! Exercise operator control while a simulated agent turn is in flight.
use crossterm::event::{Event, KeyCode, KeyEvent, KeyModifiers};
use noko_tui::{
    app::App,
    bridge::{HostCommand, HostEvent, channel},
    delegator::{Delegator, HarnessId, SandboxCaps},
};
use ratatui::{Terminal, backend::TestBackend};
use std::{sync::mpsc, thread, time::Duration};

#[tokio::test]
async fn running_app_delivers_control_while_agent_turn_is_busy() {
    let caps = SandboxCaps::default();
    let mut delegator = Delegator::new(HarnessId::Codex, 1, caps, caps);
    delegator.begin_turn().unwrap();

    let (ui, mut host) = channel();
    let (input, events) = mpsc::channel();
    let app = thread::spawn(move || {
        let terminal = Terminal::new(TestBackend::new(80, 24)).unwrap();
        App::new(ui).run_with_events(terminal, events)
    });

    let id = "00000000-0000-0000-0000-000000000001";
    for c in format!("/cancel {id}").chars() {
        input
            .send(Ok(Event::Key(KeyEvent::new(
                KeyCode::Char(c),
                KeyModifiers::NONE,
            ))))
            .unwrap();
    }
    input
        .send(Ok(Event::Key(KeyEvent::new(
            KeyCode::Enter,
            KeyModifiers::NONE,
        ))))
        .unwrap();
    let command = tokio::time::timeout(Duration::from_secs(2), host.commands.recv())
        .await
        .unwrap();
    assert_eq!(
        command,
        Some(HostCommand::CancelDrone {
            drone_id: id.into()
        })
    );
    host.events
        .send_replace(HostEvent::ControlResult(Ok("accepted".into())));
    // The in-flight turn remains active until explicitly cancelled.
    assert!(delegator.begin_turn().is_err());
    delegator.abort_turn().unwrap();

    input
        .send(Ok(Event::Key(KeyEvent::new(
            KeyCode::Char('q'),
            KeyModifiers::NONE,
        ))))
        .unwrap();
    app.join().unwrap().unwrap();
}

#[test]
fn cancellation_stops_active_app() {
    let (ui, _host) = channel();
    let (_input, events) = mpsc::channel();
    let cancel = tokio_util::sync::CancellationToken::new();
    let worker_cancel = cancel.clone();
    let (done, result) = mpsc::channel();
    let worker = thread::spawn(move || {
        let terminal = Terminal::new(TestBackend::new(80, 24)).unwrap();
        done.send(App::new(ui).run_with_events_cancel(terminal, events, &worker_cancel))
            .unwrap();
    });
    thread::sleep(Duration::from_millis(50));
    cancel.cancel();
    result
        .recv_timeout(Duration::from_secs(2))
        .unwrap()
        .unwrap();
    worker.join().unwrap();
}
