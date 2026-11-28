use chrono::Utc;
use noko_session::model::{FailureKind, SessionStatus};
use noko_store_sqlite::policy::{
    CURRENT_GENERATION, REGISTERED_SOURCES, SnapshotMeta, TerminalWriteInput,
    decide_terminal_write, has_complete_path,
};

#[test]
fn complete_generation_paths_match_model() {
    for generation in 0..=14 {
        assert_eq!(
            has_complete_path(generation, CURRENT_GENERATION, REGISTERED_SOURCES),
            (9..=13).contains(&generation)
        );
    }
}

#[test]
fn terminal_guard_honors_pending_and_terminal_precedence() {
    let now = Utc::now();
    let running = SnapshotMeta {
        status: SessionStatus::Running,
        failure_kind: None,
        updated_at: now,
    };
    let mut input = TerminalWriteInput {
        has_attempt: true,
        stored: Some(running),
        incoming: SnapshotMeta {
            status: SessionStatus::Completed,
            failure_kind: None,
            updated_at: now,
        },
        pending_cancel: true,
        pending_handover: false,
        is_cancellation: false,
    };
    assert!(decide_terminal_write(&input).is_err());
    input.pending_handover = true;
    input.incoming.status = SessionStatus::Failed;
    input.incoming.failure_kind = Some(FailureKind::Stalled);
    assert!(decide_terminal_write(&input).is_ok());
    input.stored = Some(input.incoming.clone());
    input.incoming.status = SessionStatus::Running;
    assert!(decide_terminal_write(&input).is_err());
    input.has_attempt = false;
    assert!(decide_terminal_write(&input).is_ok());
}
