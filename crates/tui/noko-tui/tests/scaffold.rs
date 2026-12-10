use crossterm::event::{Event, KeyCode, KeyEvent, KeyModifiers};
use noko_tui::{
    app::App,
    bridge::{ExecutionMode, HostCommand, HostEvent, TuiBackendMode, channel},
};
use ratatui::{Terminal, backend::TestBackend};
use std::{io, path::PathBuf, sync::mpsc, thread, time::Duration};
use url::Url;

#[test]
fn all_modes_bind_serve() {
    let modes = [
        TuiBackendMode::EmbeddedServe,
        TuiBackendMode::LocalDaemon {
            socket_path: PathBuf::from("/tmp/synthetic.sock"),
        },
        TuiBackendMode::RemoteServe {
            endpoint: Url::parse("https://example.invalid").expect("synthetic URL"),
        },
    ];
    for mode in modes {
        assert_eq!(mode.execution_mode(), ExecutionMode::Serve);
    }
}

#[test]
fn test_backend_displays_latest_host_event_and_sends_refresh() {
    let (ui, mut host) = channel();
    host.events.send(HostEvent::Ready).expect("UI connected");
    let mut app = App::new(ui);
    let mut terminal = Terminal::new(TestBackend::new(40, 4)).expect("terminal");
    app.draw(&mut terminal).expect("draw");
    let row = (0..40)
        .map(|x| terminal.backend().buffer()[(x, 0)].symbol())
        .collect::<String>();
    assert!(row.starts_with("noko tui | Connected"));
    host.events
        .send(HostEvent::Disconnected("synthetic".into()))
        .expect("UI connected");
    app.draw(&mut terminal).expect("draw disconnected");
    let row = (0..40)
        .map(|x| terminal.backend().buffer()[(x, 0)].symbol())
        .collect::<String>();
    assert!(row.starts_with("noko tui | Disconnected: synthetic"));
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::NONE,
    )));
    assert_eq!(host.commands.try_recv(), Ok(HostCommand::Refresh));
}

#[test]
fn bounded_commands_report_backpressure_and_events_coalesce() {
    let (mut ui, host) = channel();
    for _ in 0..256 {
        ui.try_send(HostCommand::Refresh).expect("capacity");
    }
    assert!(ui.try_send(HostCommand::Refresh).is_err());
    host.events.send(HostEvent::Ready).expect("UI connected");
    host.events
        .send(HostEvent::Disconnected("synthetic".into()))
        .expect("UI connected");
    assert_eq!(ui.latest(), HostEvent::Disconnected("synthetic".into()));
}

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

#[test]
fn event_loop_quits_and_forwards_refresh() {
    for quit in [KeyCode::Char('q'), KeyCode::Esc] {
        let (ui, mut host) = channel();
        let (events, rx) = mpsc::channel();
        let (done, result) = mpsc::channel();
        let worker = thread::spawn(move || {
            let terminal = Terminal::new(TestBackend::new(40, 4)).expect("terminal");
            done.send(App::new(ui).run_with_events(terminal, rx))
                .expect("result receiver");
        });
        events
            .send(Ok(key(KeyCode::Char('r'))))
            .expect("send refresh");
        events.send(Ok(key(quit))).expect("send quit");
        result
            .recv_timeout(Duration::from_secs(2))
            .expect("loop should quit")
            .expect("successful quit");
        worker.join().expect("loop thread");
        assert_eq!(host.commands.try_recv(), Ok(HostCommand::Refresh));
    }
}

#[test]
fn event_loop_returns_input_errors_and_disconnects() {
    for disconnect in [false, true] {
        let (ui, _host) = channel();
        let (events, rx) = mpsc::channel();
        let (done, result) = mpsc::channel();
        let worker = thread::spawn(move || {
            let terminal = Terminal::new(TestBackend::new(40, 4)).expect("terminal");
            done.send(App::new(ui).run_with_events(terminal, rx))
                .expect("result receiver");
        });
        if !disconnect {
            events
                .send(Err(io::Error::other("synthetic input error")))
                .expect("send error");
        }
        drop(events);
        let error = result
            .recv_timeout(Duration::from_secs(2))
            .expect("loop should exit")
            .expect_err("input must fail");
        assert_eq!(
            error.to_string(),
            if disconnect {
                "terminal input stopped"
            } else {
                "synthetic input error"
            }
        );
        worker.join().expect("loop thread");
    }
}

#[test]
fn refresh_backpressure_is_visible_without_losing_host_status() {
    let (ui, host) = channel();
    for _ in 0..256 {
        ui.try_send(HostCommand::Refresh)
            .expect("fill command queue");
    }
    host.events.send(HostEvent::Ready).expect("UI connected");
    let mut app = App::new(ui);
    app.handle_event(key(KeyCode::Char('r')));
    let mut terminal = Terminal::new(TestBackend::new(100, 4)).expect("terminal");
    app.draw(&mut terminal).expect("draw");
    let row = (0..100)
        .map(|x| terminal.backend().buffer()[(x, 3)].symbol())
        .collect::<String>();
    assert!(row.starts_with("Refresh failed:"), "{row}");
}

#[test]
fn deterministic_controls_and_palette_are_keyboard_driven() {
    use noko_tui::shell::{Bot, ControlCommand, Topic};
    let (ui, _host) = channel();
    let (tx, rx) = mpsc::sync_channel(1);
    let mut app = App::new(ui);
    app.set_control_sender(tx);
    app.set_bots(vec![Bot {
        name: "MainBot".into(),
        expanded: true,
        topics: vec![Topic {
            name: "topic:test".into(),
            expanded: true,
            drones: vec!["#104".into()],
        }],
    }]);
    let mut terminal = Terminal::new(TestBackend::new(80, 24)).expect("terminal");
    app.draw(&mut terminal).expect("draw");
    let text = terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|c| c.symbol())
        .collect::<String>();
    assert!(text.contains("MainBot") && text.contains("topic:test") && text.contains("#104"));
    app.handle_event(key(KeyCode::Enter));
    app.draw(&mut terminal).expect("draw collapsed");
    let text = terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|c| c.symbol())
        .collect::<String>();
    assert!(!text.contains("topic:test"));
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('k'),
        KeyModifiers::CONTROL,
    )));
    app.draw(&mut terminal).expect("draw palette");
    let text = terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|c| c.symbol())
        .collect::<String>();
    assert!(text.contains("Command Palette"));
    app.handle_event(key(KeyCode::Char('8')));
    for c in "/answer 1 2 3".chars() {
        app.handle_event(key(KeyCode::Char(c)));
    }
    app.handle_event(key(KeyCode::Enter));
    assert_eq!(
        rx.try_recv(),
        Ok(ControlCommand::Answer {
            drone: 1,
            request: 2,
            option: 3
        })
    );
    for (input, expected) in [
        ("/approve 4", ControlCommand::Approve { proposal: 4 }),
        ("/cancel 5", ControlCommand::Cancel { drone: 5 }),
        ("/handover 6", ControlCommand::Handover { drone: 6 }),
    ] {
        for c in input.chars() {
            app.handle_event(key(KeyCode::Char(c)));
        }
        app.handle_event(key(KeyCode::Enter));
        assert_eq!(rx.try_recv(), Ok(expected));
    }
}

#[test]
fn shell_frame_snapshot() {
    let (ui, _host) = channel();
    let mut app = App::new(ui);
    let mut terminal = Terminal::new(TestBackend::new(40, 6)).expect("terminal");
    app.draw(&mut terminal).expect("draw");
    terminal.backend().assert_buffer_lines([
        "noko tui | Connecting | Topic: - | Bot: ",
        "┌Navigation────────────┐┌Bot Chat──────┐",
        "│[1] Bot Chat          ││No data       │",
        "└──────────────────────┘└──────────────┘",
        "/answer /approve /cancel /handover | Ctr",
        "                                        ",
    ]);
}

#[test]
fn shell_80_column_snapshots() {
    use noko_tui::shell::{Bot, Topic};

    fn padded(text: &str, width: usize) -> String {
        let mut chars: Vec<char> = text.chars().take(width).collect();
        chars.resize(width, ' ');
        chars.into_iter().collect()
    }
    fn fixture() -> (App, Terminal<TestBackend>) {
        let (ui, _host) = channel();
        let mut app = App::new(ui);
        app.set_bots(vec![Bot {
            name: "MainBot".into(),
            expanded: true,
            topics: vec![Topic {
                name: "topic:test".into(),
                expanded: true,
                drones: vec!["#104".into()],
            }],
        }]);
        (
            app,
            Terminal::new(TestBackend::new(80, 24)).expect("terminal"),
        )
    }
    fn expected(expanded: bool, palette: bool, editing: bool) -> Vec<String> {
        let mut lines = vec![padded(
            "noko tui | Connecting | Topic: - | Bot: MainBot | ACP: - | Needs: -",
            80,
        )];
        lines.push(format!(
            "┌Navigation{}┐┌Bot Chat{}┐",
            "─".repeat(12),
            "─".repeat(46)
        ));
        let mut rail = vec![
            "[1] Bot Chat",
            "[2] Drones & D18/D27",
            "[3] NeedsYou",
            "[4] Workflows",
            "[5] Tasks & Knowledge",
            "[6] Plugins",
            "[7] ACP & Mesh",
            "[8] Settings",
            "--- Bots / Topics ---",
            if expanded {
                "> v MainBot"
            } else {
                "> > MainBot"
            },
        ];
        if expanded {
            rail.extend(["    v topic:test", "      #104"]);
        }
        for index in 0..19 {
            let left = padded(rail.get(index).copied().unwrap_or(""), 22);
            let right = padded(if index == 0 { "No data available" } else { "" }, 54);
            lines.push(format!("│{left}││{right}│"));
        }
        lines.push(format!("└{}┘└{}┘", "─".repeat(22), "─".repeat(54)));
        lines.push(padded(
            if editing {
                "> /"
            } else {
                "/answer /approve /cancel /handover | Ctrl+K | q quit"
            },
            80,
        ));
        lines.push(padded(if editing { "Use /answer <drone> <request> <option>, /approve <proposal>, /cancel <drone>, or /handover <drone>" } else { "" }, 80));
        if palette {
            let options = [
                "[1] Bot Chat",
                "[2] Drones & D18/D27",
                "[3] NeedsYou",
                "[4] Workflows",
                "[5] Tasks & Knowledge",
                "[6] Plugins",
                "[7] ACP & Mesh",
                "[8] Settings",
            ];
            let mut popup = vec![format!("┌Command Palette (Esc closes){}┐", "─".repeat(18))];
            popup.extend(
                options
                    .iter()
                    .map(|option| format!("│{}│", padded(option, 46))),
            );
            popup.push(format!("└{}┘", "─".repeat(46)));
            for (offset, replacement) in popup.iter().enumerate() {
                let mut row: Vec<char> = lines[4 + offset].chars().collect();
                for (column, character) in replacement.chars().enumerate() {
                    row[16 + column] = character;
                }
                lines[4 + offset] = row.into_iter().collect();
            }
        }
        lines
    }
    let (mut app, mut terminal) = fixture();
    app.draw(&mut terminal).expect("expanded");
    terminal
        .backend()
        .assert_buffer_lines(expected(true, false, false));
    app.handle_event(key(KeyCode::Enter));
    app.draw(&mut terminal).expect("collapsed");
    terminal
        .backend()
        .assert_buffer_lines(expected(false, false, false));
    app.handle_event(key(KeyCode::Enter));
    app.handle_event(Event::Key(KeyEvent::new(
        KeyCode::Char('k'),
        KeyModifiers::CONTROL,
    )));
    app.draw(&mut terminal).expect("palette");
    terminal
        .backend()
        .assert_buffer_lines(expected(true, true, false));
    app.handle_event(key(KeyCode::Esc));
    app.handle_event(key(KeyCode::Char('/')));
    app.handle_event(key(KeyCode::Enter));
    app.handle_event(key(KeyCode::Char('/')));
    app.draw(&mut terminal).expect("editing with notice");
    terminal
        .backend()
        .assert_buffer_lines(expected(true, false, true));
}
