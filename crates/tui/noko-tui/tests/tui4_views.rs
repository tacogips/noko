use noko_tui::views::{agents_mesh, plugins, settings, tasks_knowledge, workflows};
use ratatui::{Terminal, backend::TestBackend};
use std::sync::mpsc;

fn screen(terminal: &Terminal<TestBackend>) -> String {
    terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|c| c.symbol())
        .collect()
}

#[test]
fn workflow_catalog_filters_and_forwards_launcher() {
    let data = vec![
        workflows::Workflow {
            id: "wf-1".into(),
            name: "Build".into(),
            scope: "team".into(),
            provenance: "local".into(),
            activation: "active".into(),
            valid: true,
            digest: "sha256:abc".into(),
            versions: vec!["v1".into(), "v2".into()],
        },
        workflows::Workflow {
            name: "Hidden".into(),
            ..Default::default()
        },
    ];
    let filter = workflows::Filter {
        query: "build".into(),
        scope: Some("team".into()),
        ..Default::default()
    };
    let mut terminal = Terminal::new(TestBackend::new(120, 8)).unwrap();
    terminal
        .draw(|f| workflows::render(f, f.area(), &data, &filter))
        .unwrap();
    let text = screen(&terminal);
    assert!(text.contains("Build [valid]"));
    assert!(text.contains("sha256:abc"));
    assert!(text.contains("v1, v2"));
    assert!(!text.contains("Hidden"));
    let (tx, rx) = mpsc::sync_channel(1);
    let action = workflows::Action::Launch {
        workflow_id: "wf-1".into(),
        variables: vec![("x".into(), "y".into())],
    };
    workflows::submit(&tx, action.clone()).unwrap();
    assert_eq!(rx.try_recv().unwrap(), action);
}

#[test]
fn task_board_and_note_reader_use_mock_snapshots() {
    let tasks = vec![tasks_knowledge::Task {
        id: "t1".into(),
        parent: Some("root".into()),
        title: "Review".into(),
        status: tasks_knowledge::KanbanStatus::Blocked,
        origin: tasks_knowledge::TaskOrigin::Discovery {
            cycle: 1,
            drone_id: "drone".into(),
        },
        lease: None,
    }];
    let notes = vec![tasks_knowledge::Note {
        id: "n1".into(),
        title: "Finding".into(),
        excerpt: "match".into(),
        body: "Synthetic note body".into(),
    }];
    let mut terminal = Terminal::new(TestBackend::new(120, 10)).unwrap();
    terminal
        .draw(|f| tasks_knowledge::render(f, f.area(), &tasks, &notes, Some("n1")))
        .unwrap();
    let text = screen(&terminal);
    for expected in ["Blocked", "root", "Discovery", "Synthetic note body"] {
        assert!(text.contains(expected), "{expected}");
    }
    let (tx, rx) = mpsc::sync_channel(1);
    tasks_knowledge::submit(
        &tx,
        tasks_knowledge::Action::Promote {
            note_id: "n1".into(),
        },
    )
    .unwrap();
    assert_eq!(
        rx.try_recv().unwrap(),
        tasks_knowledge::Action::Promote {
            note_id: "n1".into()
        }
    );
}

#[test]
fn plugin_catalog_shows_redacted_log_and_policy() {
    let data = vec![plugins::Plugin {
        id: "p1".into(),
        name: "Example".into(),
        enabled: true,
        pinned_actions: vec!["check".into()],
        sandbox_preview: settings::SandboxPluginBinaryPolicy {
            denied_executables: vec!["restricted".into()],
            ..Default::default()
        },
        redacted_log: vec!["safe log".into()],
    }];
    let mut terminal = Terminal::new(TestBackend::new(100, 8)).unwrap();
    terminal
        .draw(|f| plugins::render(f, f.area(), &data, "example"))
        .unwrap();
    let text = screen(&terminal);
    for expected in ["Example", "enabled", "check", "restricted", "safe log"] {
        assert!(text.contains(expected));
    }
    let (tx, _rx) = mpsc::sync_channel(0);
    assert!(plugins::submit(&tx, plugins::Action::Disable { id: "p1".into() }).is_err());
}

#[test]
fn mesh_dashboard_clamps_quotas_and_displays_pool_alerts() {
    let data = agents_mesh::Snapshot {
        harnesses: vec!["Codex".into()],
        sessions: vec!["s1".into()],
        routing: vec!["worker=Codex".into()],
        alerts: vec!["Blocked".into(), "429 spike".into()],
        nodes: vec![agents_mesh::Node {
            name: "node".into(),
            cpu: "2".into(),
            ram: "4G".into(),
            slots: "1/2".into(),
        }],
        quotas: vec![agents_mesh::Quota {
            provider: "mock".into(),
            percent: 255,
        }],
    };
    let mut terminal = Terminal::new(TestBackend::new(100, 12)).unwrap();
    terminal
        .draw(|f| agents_mesh::render(f, f.area(), &data))
        .unwrap();
    let text = screen(&terminal);
    for expected in [
        "Codex",
        "worker=Codex",
        "Blocked",
        "429 spike",
        "RAM 4G",
        "[##########] 100%",
    ] {
        assert!(text.contains(expected), "{expected}");
    }
}

#[test]
fn settings_renders_host_diagnostics() {
    let data = settings::Snapshot {
        profiles: vec!["default".into()],
        current_profile: "default".into(),
        connection: noko_tui::bridge::TuiBackendMode::EmbeddedServe,
        monitor_interval: "15m".into(),
        sandbox_ceiling: settings::SandboxPluginBinaryPolicy {
            denied_executables: vec!["restricted".into()],
            ..Default::default()
        },
        redacted_diagnostics: vec!["[redacted]".into()],
    };
    let mut terminal = Terminal::new(TestBackend::new(100, 9)).unwrap();
    terminal
        .draw(|f| settings::render(f, f.area(), &data))
        .unwrap();
    let text = screen(&terminal);
    for expected in ["EmbeddedServe", "15m", "restricted", "[redacted]"] {
        assert!(text.contains(expected));
    }
}

#[test]
fn plugin_requests_reach_host_unchanged() {
    let (tx, rx) = mpsc::sync_channel(4);
    let requests = [
        plugins::Action::Install {
            id: "install-id".into(),
        },
        plugins::Action::Link {
            path: "/synthetic/plugin".into(),
        },
        plugins::Action::Enable {
            id: "enable-id".into(),
        },
        plugins::Action::RunPinned {
            id: "run-id".into(),
            action: "inspect".into(),
        },
    ];
    for request in &requests {
        plugins::submit(&tx, request.clone()).unwrap();
    }
    for request in requests {
        assert_eq!(rx.try_recv().unwrap(), request);
    }
}

#[test]
fn workflow_diff_displays_host_text() {
    let diff = workflows::Diff {
        workflow_id: "wf".into(),
        from: "v1".into(),
        to: "v2".into(),
        text: "-old\n+new".into(),
    };
    let mut terminal = Terminal::new(TestBackend::new(80, 8)).unwrap();
    terminal
        .draw(|f| workflows::render_diff(f, f.area(), &diff, 0))
        .unwrap();
    let text = screen(&terminal);
    assert!(text.contains("-old"));
    assert!(text.contains("+new"));
}

#[test]
fn plugin_log_retains_recent_tail() {
    let mut logs = vec!["old omitted".to_owned()];
    logs.extend((0..plugins::LOG_TAIL_LIMIT).map(|n| format!("line {n}")));
    let data = [plugins::Plugin {
        name: "Example".into(),
        redacted_log: logs,
        ..Default::default()
    }];
    let mut terminal = Terminal::new(TestBackend::new(80, 8)).unwrap();
    terminal
        .draw(|f| plugins::render(f, f.area(), &data, ""))
        .unwrap();
    let text = screen(&terminal);
    assert!(!text.contains("old omitted"));
    assert!(text.contains("line 0"));
    terminal
        .draw(|f| plugins::render_scrolled(f, f.area(), &data, "", 47))
        .unwrap();
    assert!(screen(&terminal).contains("line 49"));
}

#[test]
fn plugin_search_can_page_past_the_first_bounded_result_set() {
    let data: Vec<_> = (0..=plugins::SEARCH_LIMIT)
        .map(|index| plugins::Plugin {
            name: format!("Plugin {index}"),
            ..Default::default()
        })
        .collect();
    let mut terminal = Terminal::new(TestBackend::new(80, 8)).unwrap();
    terminal
        .draw(|frame| {
            plugins::render_page(
                frame,
                frame.area(),
                &data,
                "Plugin",
                plugins::SEARCH_LIMIT,
                0,
            )
        })
        .unwrap();
    assert!(screen(&terminal).contains("Plugin 100"));
}
