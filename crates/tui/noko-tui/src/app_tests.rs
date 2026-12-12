use super::*;
use crate::bridge::channel;
use crossterm::event::{KeyEvent, KeyModifiers};
use ratatui::{
    backend::{ClearType, TestBackend, WindowSize},
    buffer::Cell,
    layout::{Position, Size},
};
use std::collections::VecDeque;

#[test]
fn monitor_snapshot_is_visible_in_drone_view() {
    let (ui, host) = channel();
    let mut app = App::new(ui);
    host.events.send_replace(HostEvent::Snapshot {
        drones: serde_json::json!([]),
        tasks: vec![],
        workflows: serde_json::json!([]),
        monitors: serde_json::json!([{ "session_id": "synthetic-session", "epoch": 3, "active": true, "intervention_count": 2, "restart_count": 1 }]),
        plugins: serde_json::Value::Null, settings: serde_json::Value::Null, unavailable: vec![],
    });
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('2'),
        KeyModifiers::NONE,
    )));
    let mut terminal = Terminal::new(TestBackend::new(120, 24)).unwrap();
    app.draw(&mut terminal).unwrap();
    let text: String = terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|cell| cell.symbol())
        .collect();
    assert!(text.contains("synthetic-session"));
    assert!(text.contains("interventions 2"));
}

#[test]
fn uuid_cancel_reaches_bounded_host_queue() {
    let (ui, mut host) = channel();
    let mut app = App::new(ui);
    app.shell.editing = true;
    app.shell.input = "/cancel 018f0000-0000-7000-8000-000000000001".into();
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        host.commands.try_recv().unwrap(),
        HostCommand::CancelDrone {
            drone_id: "018f0000-0000-7000-8000-000000000001".into()
        }
    );
}

#[test]
fn combined_host_snapshot_renders_tasks_and_survives_control_results() {
    let (ui, host) = channel();
    let mut app = App::new(ui);
    let task: noko_tasks::WorkItem = serde_json::from_value(serde_json::json!({
        "id": "018f0000-0000-7000-8000-000000000001", "kind": "Task",
        "title": "host task", "status": "Blocked", "revision": 1,
        "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z"
    }))
    .unwrap();
    host.events.send_replace(HostEvent::Snapshot {
        drones: serde_json::json!([]),
        tasks: vec![noko_app_core::tui_bridge::TaskSnapshot {
            item: task,
            parent: None,
            origin: None,
            lease: None,
        }],
        workflows: serde_json::json!([]),
        monitors: serde_json::json!([]),
        plugins: serde_json::Value::Null,
        settings: serde_json::Value::Null,
        unavailable: vec![],
    });
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('5'),
        KeyModifiers::NONE,
    )));
    let mut terminal = Terminal::new(TestBackend::new(100, 24)).unwrap();
    app.draw(&mut terminal).unwrap();
    host.events
        .send_replace(HostEvent::ControlResult(Ok("done".into())));
    app.draw(&mut terminal).unwrap();
    let text: String = terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|cell| cell.symbol())
        .collect();
    assert!(text.contains("host task"));
    assert!(text.contains("Blocked"));
}

#[test]
fn host_workflow_snapshot_is_rendered() {
    let (ui, host) = channel();
    let mut app = App::new(ui);
    host.events.send_replace(HostEvent::Snapshot {
        drones: serde_json::json!([]),
        tasks: vec![],
        workflows: serde_json::json!([{ "id": "host-workflow", "digest": "abc123" }]),
        monitors: serde_json::json!([]),
        plugins: serde_json::Value::Null,
        settings: serde_json::Value::Null,
        unavailable: vec![],
    });
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('4'),
        KeyModifiers::NONE,
    )));
    let mut terminal = Terminal::new(TestBackend::new(100, 24)).unwrap();
    app.draw(&mut terminal).unwrap();
    let text: String = terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|cell| cell.symbol())
        .collect();
    assert!(text.contains("host-workflow"));
    assert!(text.contains("abc123"));
}

#[test]
fn host_diff_and_stale_snapshot_are_rendered() {
    let (ui, host) = channel();
    let mut app = App::new(ui);
    host.events.send_replace(HostEvent::Snapshot {
        drones: serde_json::json!([]), tasks: vec![],
        workflows: serde_json::json!([{ "id": "example", "digest": "abc", "diff": {
            "from": "old", "to": "new", "text": "+ host generated change"
        }}]),
        monitors: serde_json::json!([{ "session_id": "retained-monitor" }]),
        plugins: serde_json::json!([{ "id": "retained-plugin" }]),
        settings: serde_json::json!({"profiles": ["one"], "current_profile": "one", "monitor_interval": "15s"}),
        unavailable: vec![],
    });
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('4'),
        KeyModifiers::NONE,
    )));
    let mut terminal = Terminal::new(TestBackend::new(120, 24)).unwrap();
    app.draw(&mut terminal).unwrap();
    host.events.send_replace(HostEvent::Snapshot {
        drones: serde_json::Value::Null,
        tasks: vec![],
        workflows: serde_json::Value::Null,
        monitors: serde_json::Value::Null,
        plugins: serde_json::Value::Null,
        settings: serde_json::Value::Null,
        unavailable: [
            "drones",
            "tasks",
            "workflows",
            "monitors",
            "plugins",
            "settings",
        ]
        .into_iter()
        .map(str::to_owned)
        .collect(),
    });
    app.draw(&mut terminal).unwrap();
    let text: String = terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|cell| cell.symbol())
        .collect();
    assert!(text.contains("Unavailable (stale)"));
    assert!(text.contains("host generated change"));
    assert_eq!(app.shell.plugins[0].id, "retained-plugin");
    assert_eq!(app.shell.settings.current_profile, "one");
    assert_eq!(app.shell.settings.monitor_interval, "15s");
    assert_eq!(
        app.shell.host_monitors.as_ref().unwrap()[0]["session_id"],
        "retained-monitor"
    );
}

#[test]
fn ctrl_c_quits_even_while_editing() {
    let (ui, _host) = channel();
    let mut app = App::new(ui);
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('/'),
        KeyModifiers::NONE,
    )));
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('c'),
        KeyModifiers::CONTROL,
    )));
    assert!(app.quit);
}

#[test]
fn replacing_bots_clamps_selection() {
    let (ui, _host) = channel();
    let mut app = App::new(ui);
    let bot = |name: &str| Bot {
        name: name.into(),
        topics: vec![],
        expanded: false,
    };
    app.set_bots(vec![bot("a"), bot("b"), bot("c")]);
    app.shell.selected = 1;
    app.set_bots(vec![bot("a"), bot("b")]);
    assert_eq!(app.shell.selected, 1);
    app.set_bots(vec![bot("a")]);
    assert_eq!(app.shell.selected, 0);
}

#[test]
fn navigation_renders_injected_host_snapshots() {
    use crate::views::bot_chat::{BotChat, ChatEntry};
    let (ui, _host) = channel();
    let mut app = App::new(ui);
    app.set_chat(BotChat {
        entries: vec![ChatEntry::Message {
            speaker: "bot".into(),
            text: "snapshot text".into(),
        }],
    });
    let mut terminal = Terminal::new(TestBackend::new(80, 24)).expect("terminal");
    app.draw(&mut terminal).expect("draw");
    let text: String = terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|cell| cell.symbol())
        .collect();
    assert!(text.contains("snapshot text"));
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('2'),
        KeyModifiers::NONE,
    )));
    app.draw(&mut terminal).expect("draw");
    let text: String = terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|cell| cell.symbol())
        .collect();
    assert!(text.contains("Drone Inspector"));
}

#[test]
fn navigation_renders_workflow_and_plugin_snapshots() {
    let (ui, _host) = channel();
    let mut app = App::new(ui);
    app.set_workflows(
        vec![crate::views::workflows::Workflow {
            name: "Synthetic workflow".into(),
            ..Default::default()
        }],
        None,
    );
    app.set_plugins(vec![crate::views::plugins::Plugin {
        name: "Synthetic plugin".into(),
        ..Default::default()
    }]);
    let mut terminal = Terminal::new(TestBackend::new(100, 24)).unwrap();
    for (key, expected) in [('4', "Synthetic workflow"), ('6', "Synthetic plugin")] {
        app.handle_event(Event::Key(KeyEvent::new(
            KeyCode::Char(key),
            KeyModifiers::NONE,
        )));
        app.draw(&mut terminal).unwrap();
        let text: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|cell| cell.symbol())
            .collect();
        assert!(text.contains(expected), "{expected}");
    }
}

#[test]
fn input_loop_preserves_full_queue_and_quit() {
    let events = vec![
        Event::FocusGained,
        Event::FocusLost,
        Event::Resize(80, 24),
        Event::Key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE)),
    ];
    let mut source = VecDeque::from(events.clone());
    let (tx, rx) = mpsc::sync_channel(1);
    let stop = Arc::new(AtomicBool::new(false));
    let input_stop = Arc::clone(&stop);
    let worker = thread::spawn(move || {
        let remaining = std::cell::Cell::new(source.len());
        input_loop(
            &tx,
            &input_stop,
            |_| {
                if remaining.get() == 0 {
                    thread::sleep(Duration::from_millis(1));
                }
                Ok(remaining.get() > 0)
            },
            || {
                remaining.set(remaining.get() - 1);
                source
                    .pop_front()
                    .ok_or_else(|| io::Error::other("unexpected read"))
            },
        );
    });
    let (ui, _host) = channel();
    let mut app = App::new(ui);
    let mut received = Vec::new();
    while !app.quit {
        thread::sleep(Duration::from_millis(20));
        let event = rx
            .recv_timeout(Duration::from_secs(1))
            .expect("input")
            .expect("event");
        app.handle_event(event.clone());
        received.push(event);
    }
    stop.store(true, Ordering::Relaxed);
    drop(rx);
    worker.join().expect("input worker");
    assert_eq!(received, events);
}

struct BlockingBackend {
    inner: TestBackend,
    entered: mpsc::Sender<()>,
    release: mpsc::Receiver<()>,
}

impl Backend for BlockingBackend {
    type Error = io::Error;
    fn draw<'a, I>(&mut self, content: I) -> io::Result<()>
    where
        I: Iterator<Item = (u16, u16, &'a Cell)>,
    {
        self.entered.send(()).map_err(io::Error::other)?;
        self.release.recv().map_err(io::Error::other)?;
        self.inner.draw(content).map_err(io::Error::other)
    }
    fn hide_cursor(&mut self) -> io::Result<()> {
        self.inner.hide_cursor().map_err(io::Error::other)
    }
    fn show_cursor(&mut self) -> io::Result<()> {
        self.inner.show_cursor().map_err(io::Error::other)
    }
    fn get_cursor_position(&mut self) -> io::Result<Position> {
        self.inner.get_cursor_position().map_err(io::Error::other)
    }
    fn set_cursor_position<P: Into<Position>>(&mut self, position: P) -> io::Result<()> {
        self.inner
            .set_cursor_position(position)
            .map_err(io::Error::other)
    }
    fn clear(&mut self) -> io::Result<()> {
        self.inner.clear().map_err(io::Error::other)
    }
    fn clear_region(&mut self, kind: ClearType) -> io::Result<()> {
        self.inner.clear_region(kind).map_err(io::Error::other)
    }
    fn size(&self) -> io::Result<Size> {
        self.inner.size().map_err(io::Error::other)
    }
    fn window_size(&mut self) -> io::Result<WindowSize> {
        self.inner.window_size().map_err(io::Error::other)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush().map_err(io::Error::other)
    }
}

#[test]
fn run_with_events_quits_while_terminal_draw_is_blocked() {
    let (entered, entered_rx) = mpsc::channel();
    let (release, release_rx) = mpsc::channel();
    let backend = BlockingBackend {
        inner: TestBackend::new(80, 24),
        entered,
        release: release_rx,
    };
    let terminal = Terminal::new(backend).expect("terminal");
    let (ui, _host) = channel();
    let (events, event_rx) = mpsc::channel();
    let (result_tx, result_rx) = mpsc::channel();
    let runner = thread::spawn(move || {
        let result = App::new(ui).run_with_events(terminal, event_rx);
        let _ = result_tx.send(result);
    });
    entered_rx
        .recv_timeout(Duration::from_secs(1))
        .expect("draw entered");
    events
        .send(Ok(Event::Key(KeyEvent::new(
            KeyCode::Char('q'),
            KeyModifiers::NONE,
        ))))
        .expect("quit");
    let result = result_rx.recv_timeout(Duration::from_secs(1));
    release.send(()).expect("release backend");
    assert!(result.expect("quit returned while draw blocked").is_ok());
    runner.join().expect("runner");
}

#[test]
fn idle_loop_draws_only_when_dirty() {
    let (entered, entered_rx) = mpsc::channel();
    let (release, release_rx) = mpsc::channel();
    for _ in 0..1000 {
        release.send(()).expect("pre-release draws");
    }
    let backend = BlockingBackend {
        inner: TestBackend::new(80, 24),
        entered,
        release: release_rx,
    };
    let terminal = Terminal::new(backend).expect("terminal");
    let (ui, host) = channel();
    let (events, event_rx) = mpsc::channel();
    let runner = thread::spawn(move || {
        let mut app = App::new(ui);
        // Disable the periodic redraw so the quiet checks cannot be disturbed.
        app.idle_redraw = Duration::from_secs(3600);
        app.run_with_events(terminal, event_rx)
    });
    // Generous bound: the machine may be heavily loaded.
    let wait = Duration::from_secs(30);
    let expect_draw = || {
        entered_rx.recv_timeout(wait).expect("a frame is drawn");
    };
    // Let in-flight frames land, then count what is left.
    let quiet = |pause: Duration| {
        thread::sleep(pause);
        entered_rx.try_iter().count()
    };
    // First frame is drawn, then the idle loop stays quiet.
    expect_draw();
    let _ = quiet(Duration::from_millis(200));
    assert_eq!(quiet(Duration::from_millis(300)), 0);
    // A host snapshot change triggers a redraw.
    host.events.send(HostEvent::Ready).expect("host event");
    expect_draw();
    let _ = quiet(Duration::from_millis(200));
    assert_eq!(quiet(Duration::from_millis(300)), 0);
    // Input (including resize) triggers a redraw.
    events.send(Ok(Event::Resize(80, 24))).expect("resize");
    expect_draw();
    // The needs-you view keeps redrawing for its wall-clock countdown.
    events
        .send(Ok(Event::Key(KeyEvent::new(
            KeyCode::Char('3'),
            KeyModifiers::NONE,
        ))))
        .expect("view key");
    expect_draw();
    expect_draw();
    expect_draw();
    events
        .send(Ok(Event::Key(KeyEvent::new(
            KeyCode::Char('q'),
            KeyModifiers::NONE,
        ))))
        .expect("quit");
    assert!(runner.join().expect("runner").is_ok());
}

#[test]
fn idle_loop_redraws_periodically_without_events() {
    let (entered, entered_rx) = mpsc::channel();
    let (release, release_rx) = mpsc::channel();
    for _ in 0..1000 {
        release.send(()).expect("pre-release draws");
    }
    let backend = BlockingBackend {
        inner: TestBackend::new(80, 24),
        entered,
        release: release_rx,
    };
    let terminal = Terminal::new(backend).expect("terminal");
    let (ui, _host) = channel();
    let (events, event_rx) = mpsc::channel();
    let runner = thread::spawn(move || {
        let mut app = App::new(ui);
        app.idle_redraw = Duration::from_millis(50);
        app.run_with_events(terminal, event_rx)
    });
    // The first frame plus at least two periodic frames, with no event sent.
    for _ in 0..3 {
        entered_rx
            .recv_timeout(Duration::from_secs(30))
            .expect("a periodic frame is drawn");
    }
    events
        .send(Ok(Event::Key(KeyEvent::new(
            KeyCode::Char('q'),
            KeyModifiers::NONE,
        ))))
        .expect("quit");
    assert!(runner.join().expect("runner").is_ok());
}

#[test]
fn input_loop_exits_when_receiver_is_dropped() {
    let (tx, rx) = mpsc::sync_channel(1);
    let (started, started_rx) = mpsc::channel();
    let worker = thread::spawn(move || {
        let stop = AtomicBool::new(false);
        input_loop(
            &tx,
            &stop,
            |_| Ok(true),
            || {
                let _ = started.send(());
                Ok(Event::FocusGained)
            },
        );
    });
    started_rx
        .recv_timeout(Duration::from_secs(1))
        .expect("first event");
    started_rx
        .recv_timeout(Duration::from_secs(1))
        .expect("queue filled");
    drop(rx);
    worker.join().expect("worker exits on disconnect");
}

#[test]
fn workflow_diff_follows_selected_workflow() {
    let (ui, host) = channel();
    let mut app = App::new(ui);
    host.events.send_replace(HostEvent::Snapshot {
        drones: serde_json::json!([]),
        tasks: vec![],
        workflows: serde_json::json!([
            {"id": "first", "digest": "a", "diff": {"from": "a", "to": "b", "text": "+ first change"}},
            {"id": "second", "digest": "b", "diff": {"from": "b", "to": "c", "text": "+ second change"}}
        ]),
        monitors: serde_json::json!([]),
        plugins: serde_json::json!([]),
        settings: serde_json::json!({}),
        unavailable: vec![],
    });
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('4'),
        KeyModifiers::NONE,
    )));
    let mut terminal = Terminal::new(TestBackend::new(100, 24)).unwrap();
    app.draw(&mut terminal).unwrap();
    let content = |terminal: &Terminal<TestBackend>| -> String {
        terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|cell| cell.symbol())
            .collect()
    };
    assert!(content(&terminal).contains("first change"));
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char(']'),
        KeyModifiers::NONE,
    )));
    app.draw(&mut terminal).unwrap();
    assert!(content(&terminal).contains("second change"));
    assert!(!content(&terminal).contains("first change"));
}
