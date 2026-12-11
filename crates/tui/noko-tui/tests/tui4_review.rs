use noko_tui::views::{agents_mesh, plugins, settings, tasks_knowledge, workflows};
use ratatui::{Terminal, backend::TestBackend};
use std::sync::mpsc::{self, TrySendError};

fn screen(terminal: &Terminal<TestBackend>) -> String {
    terminal
        .backend()
        .buffer()
        .content()
        .iter()
        .map(|cell| cell.symbol())
        .collect()
}

#[test]
fn workflow_filters_exclude_query_matches_independently() {
    let base = workflows::Workflow {
        id: "build-good".into(),
        name: "Build good".into(),
        scope: "team".into(),
        provenance: "local".into(),
        activation: "active".into(),
        ..Default::default()
    };
    let entries = vec![
        base.clone(),
        workflows::Workflow {
            name: "Build wrongscope".into(),
            scope: "other".into(),
            ..base.clone()
        },
        workflows::Workflow {
            name: "Build wrongsource".into(),
            provenance: "remote".into(),
            ..base.clone()
        },
        workflows::Workflow {
            name: "Build wrongstate".into(),
            activation: "inactive".into(),
            ..base
        },
    ];
    let filter = workflows::Filter {
        query: "build".into(),
        scope: Some("team".into()),
        provenance: Some("local".into()),
        activation: Some("active".into()),
    };
    let mut terminal = Terminal::new(TestBackend::new(120, 12)).unwrap();
    terminal
        .draw(|f| workflows::render(f, f.area(), &entries, &filter))
        .unwrap();
    let text = screen(&terminal);
    assert!(text.contains("Build good"));
    for hidden in ["Build wrongscope", "Build wrongsource", "Build wrongstate"] {
        assert!(!text.contains(hidden), "{hidden}");
    }
}

#[test]
fn plugin_search_excludes_non_matching_entries() {
    let plugins = vec![
        plugins::Plugin {
            id: "one".into(),
            name: "Visible".into(),
            ..Default::default()
        },
        plugins::Plugin {
            id: "two".into(),
            name: "Hidden".into(),
            ..Default::default()
        },
    ];
    let mut terminal = Terminal::new(TestBackend::new(100, 10)).unwrap();
    terminal
        .draw(|f| plugins::render(f, f.area(), &plugins, "visible"))
        .unwrap();
    let text = screen(&terminal);
    assert!(text.contains("Visible"));
    assert!(!text.contains("Hidden"));
}

#[test]
fn absent_or_unknown_note_does_not_render_reader() {
    let notes = vec![tasks_knowledge::Note {
        id: "n1".into(),
        title: "Finding".into(),
        body: "Synthetic body".into(),
        ..Default::default()
    }];
    let mut terminal = Terminal::new(TestBackend::new(100, 12)).unwrap();
    for selected in [None, Some("unknown")] {
        terminal
            .draw(|f| tasks_knowledge::render(f, f.area(), &[], &notes, selected))
            .unwrap();
        let text = screen(&terminal);
        assert!(text.contains("Finding"));
        assert!(!text.contains("Note:"));
        assert!(!text.contains("Synthetic body"));
    }
}

#[test]
fn mesh_kill_switch_round_trips_and_rejects_full_channel() {
    let (tx, rx) = mpsc::sync_channel(1);
    let request = agents_mesh::KillSession {
        session_id: "session-1".into(),
    };
    agents_mesh::submit(&tx, request.clone()).unwrap();
    assert_eq!(
        agents_mesh::submit(&tx, request.clone()),
        Err(TrySendError::Full(request.clone()))
    );
    assert_eq!(rx.try_recv().unwrap(), request);
}

#[test]
fn workflow_task_and_settings_actions_round_trip() {
    let (tx, rx) = mpsc::sync_channel(1);
    for action in [
        workflows::Action::Diff {
            workflow_id: "wf".into(),
            from: "v1".into(),
            to: "v2".into(),
        },
        workflows::Action::Restore {
            workflow_id: "wf".into(),
            version: "v1".into(),
        },
    ] {
        workflows::submit(&tx, action.clone()).unwrap();
        assert_eq!(rx.try_recv().unwrap(), action);
    }
    let (tx, rx) = mpsc::sync_channel(1);
    for action in [
        tasks_knowledge::Action::Search {
            query: "term".into(),
        },
        tasks_knowledge::Action::MoveTask {
            task_id: "t1".into(),
            status: tasks_knowledge::KanbanStatus::Blocked,
        },
    ] {
        tasks_knowledge::submit(&tx, action.clone()).unwrap();
        assert_eq!(rx.try_recv().unwrap(), action);
    }
    let (tx, rx) = mpsc::sync_channel(1);
    for action in [
        settings::Action::SelectProfile("default".into()),
        settings::Action::SwitchConnection(noko_tui::bridge::TuiBackendMode::LocalDaemon {
            socket_path: "/synthetic/socket".into(),
        }),
        settings::Action::SetMonitorInterval("15m".into()),
        settings::Action::SetSandboxCeiling(settings::SandboxPluginBinaryPolicy {
            denied_executables: vec!["restricted".into()],
            ..Default::default()
        }),
    ] {
        settings::submit(&tx, action.clone()).unwrap();
        assert_eq!(rx.try_recv().unwrap(), action);
    }
}
