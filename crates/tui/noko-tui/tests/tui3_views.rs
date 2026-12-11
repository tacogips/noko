use noko_tui::views::{
    bot_chat::{self, BotChat, ChatEntry, ResearchPortal},
    drone_inspector::{self, DroneInspector, ManualAction, RedactedText, Step},
    needs_you::{self, Card, CardKind, NeedsYouQueue, Resolution, ResolveError},
};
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
fn mock_chat_snapshot_renders_inline_references_and_research_split() {
    let (host, events) = mpsc::channel();
    host.send(BotChat {
        entries: vec![
            ChatEntry::Message {
                speaker: "MainBot".into(),
                text: "Dispatched".into(),
            },
            ChatEntry::DroneOutput {
                id: 104,
                summary: "Tests passed".into(),
            },
            ChatEntry::ResearchThread {
                id: 12,
                summary: "Three notes".into(),
            },
        ],
        portal: Some(ResearchPortal {
            thread_id: 12,
            messages: vec!["KnowledgeBot: follow-up".into()],
        }),
    })
    .expect("host event");
    let snapshot = events.recv().expect("snapshot");
    let mut terminal = Terminal::new(TestBackend::new(120, 12)).expect("terminal");
    terminal
        .draw(|frame| bot_chat::render(frame, frame.area(), &snapshot))
        .expect("draw");
    let text = screen(&terminal);
    for expected in [
        "MainBot: Dispatched",
        "DroneOutputRef #104",
        "Tests passed",
        "ResearchThreadRef #12",
        "KnowledgeBot #12",
        "KnowledgeBot: follow-up",
    ] {
        assert!(text.contains(expected), "missing {expected}: {text}");
    }
}

#[test]
fn narrow_chat_uses_a_single_pane() {
    let chat = BotChat {
        entries: vec![ChatEntry::Message {
            speaker: "bot".into(),
            text: "hello".into(),
        }],
        portal: Some(ResearchPortal {
            thread_id: 1,
            messages: vec!["research".into()],
        }),
    };
    let mut terminal = Terminal::new(TestBackend::new(40, 6)).expect("terminal");
    terminal
        .draw(|frame| bot_chat::render(frame, frame.area(), &chat))
        .expect("draw");
    let text = screen(&terminal);
    assert!(text.contains("bot: hello"));
    assert!(!text.contains("KnowledgeBot"));
}

#[test]
fn inspector_renders_host_dag_and_supervision_and_forwards_attempt_guard() {
    let (host, events) = mpsc::channel();
    host.send(DroneInspector {
        drone_id: 104,
        steps: vec![Step {
            id: 2,
            label: "test".into(),
            status: "running".into(),
            depends_on: vec![1],
            attempt_id: 7,
            allowed_actions: vec![ManualAction::HandoverRestart],
        }],
        redacted_tail: vec![RedactedText::scrub(
            &noko_redact::Redactor::new(),
            "token=[REDACTED]",
        )],
        watchdog: "stalled; nudges 1/2".into(),
        monitor: "active".into(),
    })
    .expect("host event");
    let inspector = events.recv().expect("snapshot");
    let mut terminal = Terminal::new(TestBackend::new(100, 12)).expect("terminal");
    terminal
        .draw(|frame| drone_inspector::render(frame, frame.area(), &inspector))
        .expect("draw");
    let text = screen(&terminal);
    for expected in [
        "Drone #104",
        "#2 test [running] <- [1]",
        "D18 watchdog: stalled",
        "D27 monitor: active",
        "token=[REDACTED]",
    ] {
        assert!(text.contains(expected), "missing {expected}: {text}");
    }
    let (sender, receiver) = mpsc::sync_channel(1);
    let command = inspector
        .control(2, ManualAction::HandoverRestart)
        .expect("allowed");
    assert_eq!(command.attempt_id, 7);
    assert!(inspector.control(2, ManualAction::Cancel).is_none());
    drone_inspector::submit_control(&sender, command).expect("queued");
    assert_eq!(receiver.try_recv(), Ok(command));
}

#[test]
fn needs_you_attempt_fence_is_atomic_and_backpressure_allows_retry() {
    let queue = NeedsYouQueue::new(vec![Card {
        id: 1,
        attempt_id: 7,
        kind: CardKind::Question,
        summary: "Choose action".into(),
        deadline: Some(std::time::SystemTime::now() + std::time::Duration::from_secs(31)),
        conflict_zones: vec![],
        approval_class: None,
        resolved: false,
    }]);
    let mut terminal = Terminal::new(TestBackend::new(100, 6)).expect("terminal");
    terminal
        .draw(|frame| needs_you::render(frame, frame.area(), &queue))
        .expect("draw");
    let text = screen(&terminal);
    assert!(text.contains("Choose action") && text.contains("30s remaining"));
    let (sender, receiver) = mpsc::sync_channel(1);
    sender
        .try_send(Resolution {
            card_id: 99,
            attempt_id: 1,
            decision: "occupied".into(),
        })
        .expect("fill channel");
    assert_eq!(
        queue.resolve(1, 8, "yes".into(), &sender),
        Err(ResolveError::MissingOrResolved)
    );
    assert_eq!(
        queue.resolve(1, 7, "yes".into(), &sender),
        Err(ResolveError::Full)
    );
    assert!(!queue.cards().expect("snapshot")[0].resolved);
    receiver.try_recv().expect("drain");
    let clone = queue.clone();
    std::thread::scope(|scope| {
        let a = scope.spawn(|| queue.resolve(1, 7, "yes".into(), &sender));
        let b = scope.spawn(|| clone.resolve(1, 7, "yes".into(), &sender));
        let results = [a.join().expect("thread"), b.join().expect("thread")];
        assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
        assert_eq!(results.iter().filter(|r| r.is_err()).count(), 1);
    });
    assert_eq!(
        queue.resolve(1, 7, "again".into(), &sender),
        Err(ResolveError::MissingOrResolved)
    );
    assert_eq!(receiver.try_recv().expect("one resolution").attempt_id, 7);
    assert!(receiver.try_recv().is_err());
}

#[test]
fn disconnected_resolution_is_unavailable_and_stays_pending() {
    let queue = NeedsYouQueue::new(vec![Card {
        id: 1,
        attempt_id: 7,
        kind: CardKind::Question,
        summary: "Choose".into(),
        deadline: None,
        conflict_zones: vec![],
        approval_class: None,
        resolved: false,
    }]);
    let (sender, receiver) = mpsc::sync_channel(1);
    drop(receiver);
    assert_eq!(
        queue.resolve(1, 7, "yes".into(), &sender),
        Err(ResolveError::Unavailable)
    );
    assert!(!queue.cards().expect("snapshot")[0].resolved);
}

#[test]
fn inspector_submission_reports_full_and_disconnected() {
    use std::sync::mpsc::TrySendError;
    let request = drone_inspector::ManualControl {
        drone_id: 1,
        step_id: 2,
        attempt_id: 3,
        action: ManualAction::Cancel,
    };
    let (sender, receiver) = mpsc::sync_channel(1);
    drone_inspector::submit_control(&sender, request).unwrap();
    assert_eq!(
        drone_inspector::submit_control(&sender, request),
        Err(TrySendError::Full(request))
    );
    drop(receiver);
    assert_eq!(
        drone_inspector::submit_control(&sender, request),
        Err(TrySendError::Disconnected(request))
    );
}
