//! Answers for resume or continue of a session that has already finished.
//!
//! Riela reports a completed session and refuses a cancelled one; neither is
//! changed. Add further terminal states here so every entry point answers them
//! the same way.
use super::{ControlPlaneResult, SessionLineage, SessionMutationPayload};
use noko_session::{SessionSnapshot, SessionStatus};

/// The status word reported for a session that resume must not execute, or
/// `None` when the session is not one of the answered terminal states.
#[must_use]
pub fn terminal_status(status: SessionStatus) -> Option<&'static str> {
    match status {
        SessionStatus::Completed => Some("completed"),
        SessionStatus::Cancelled => Some("cancelled"),
        _ => None,
    }
}

/// Why a finished session cannot be resumed, or `None` for a completed one,
/// whose resume succeeds without running anything.
#[must_use]
pub fn resume_refusal(snapshot: &SessionSnapshot) -> Option<String> {
    (snapshot.status == SessionStatus::Cancelled).then(|| {
        let id = snapshot.session_id.as_str();
        format!(
            "session {id} is cancelled and cannot be resumed; rerun from a step with \
             `noko session rerun {id} <step-id>`"
        )
    })
}

/// The resume reply for an already finished session.
pub(super) fn resume_answer(snapshot: &SessionSnapshot) -> Option<SessionMutationPayload> {
    let status = terminal_status(snapshot.status)?;
    let refusal = resume_refusal(snapshot);
    Some(SessionMutationPayload {
        result: ControlPlaneResult {
            accepted: refusal.is_none(),
            status: status.into(),
            diagnostics: refusal.into_iter().collect(),
        },
        session_id: Some(snapshot.session_id.as_str().into()),
        status: Some(status.into()),
        lineage: Some(SessionLineage {
            session_id: snapshot.session_id.as_str().into(),
            parent_session_id: snapshot
                .parent_session_id
                .as_ref()
                .map(|id| id.as_str().into()),
            root_session_id: snapshot.root_session_id.as_str().into(),
            entry_mode: "resume".into(),
            source_step_id: snapshot
                .current_step_id
                .as_ref()
                .map(|id| id.as_str().into()),
        }),
    })
}

/// The reply when a finished session is sent new input, which is not stored.
pub(super) fn undelivered_input(status: SessionStatus) -> Option<ControlPlaneResult> {
    let status = terminal_status(status)?;
    Some(ControlPlaneResult {
        accepted: false,
        status: status.into(),
        diagnostics: vec![format!(
            "session is already {status}; the continuation input was not delivered"
        )],
    })
}
