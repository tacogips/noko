use noko_orchestrator::{
    caps::{LaunchDigest, WorkflowOrigin},
    db,
    receipt::{DroneCompletionReceipt, DroneTerminalStatus},
    state::{
        DroneEvent, DroneRecord, DroneState, DroneStore, EscalationAnswer, EscalationKind,
        EscalationRecord, EscalationStatus, Placement,
    },
};
use std::sync::{Arc, Barrier};

fn fixture(path: &std::path::Path, redactor: noko_redact::Redactor) -> DroneStore {
    let clock = Arc::new(noko_clock::SystemClock);
    DroneStore::new(db::open(path, clock.as_ref()).unwrap(), clock, redactor)
}
fn record() -> DroneRecord {
    DroneRecord {
        id: uuid::Uuid::now_v7().try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        state: DroneState::Queued,
        placement: Placement::Local,
        origin: WorkflowOrigin::Registered,
        launch_digest: LaunchDigest("0".repeat(64)),
        output_ref: None,
        followups: vec![],
        worktree: None,
        created_at: "2026-01-01T00:00:00Z".into(),
        updated_at: "2026-01-01T00:00:00Z".into(),
    }
}
fn setup() -> (tempfile::TempDir, DroneStore, DroneRecord) {
    let dir = tempfile::tempdir().unwrap();
    let store = fixture(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("db"),
        noko_redact::Redactor::new(),
    );
    let rec = record();
    store.create(&rec).unwrap();
    (dir, store, rec)
}
fn event(store: &mut DroneStore, rec: &DroneRecord, event: DroneEvent) -> DroneState {
    store
        .apply_event(rec.id, rec.attempt, &event)
        .unwrap()
        .unwrap()
        .state
}
#[test]
fn terminal_state_absorbing_persisted() {
    let (_dir, mut store, rec) = setup();
    assert_eq!(
        event(&mut store, &rec, DroneEvent::FailError),
        DroneState::FailedError
    );
    assert_eq!(
        event(&mut store, &rec, DroneEvent::CancelRequested),
        DroneState::FailedError
    );
    assert_eq!(
        store.get(rec.id).unwrap().unwrap().state,
        DroneState::FailedError
    );
}
#[test]
fn stale_attempt_event_ignored() {
    let (_dir, mut store, rec) = setup();
    assert!(
        store
            .apply_event(rec.id, 2_u64.try_into().unwrap(), &DroneEvent::Placed)
            .unwrap()
            .is_none()
    );
    assert_eq!(
        store.get(rec.id).unwrap().unwrap().state,
        DroneState::Queued
    );
}
#[test]
fn cancel_requires_teardown_confirmation() {
    let (_dir, mut store, rec) = setup();
    assert_eq!(
        event(&mut store, &rec, DroneEvent::CancelRequested),
        DroneState::Cancelling
    );
    assert_eq!(
        event(&mut store, &rec, DroneEvent::CancelTeardownConfirmed),
        DroneState::Cancelled
    );
}
fn escalation(rec: &DroneRecord) -> EscalationRecord {
    EscalationRecord {
        drone: rec.id,
        attempt: rec.attempt,
        request_id: "request-1".parse().unwrap(),
        kind: EscalationKind::Question {
            prompt: "secret-value".into(),
            options: vec!["secret-value".into()],
        },
        status: EscalationStatus::Pending,
    }
}
#[test]
fn escalation_resolves_once_atomic() {
    let (dir, store, rec) = setup();
    let req = escalation(&rec);
    store.create_escalation(&req).unwrap();
    drop(store);
    let barrier = Arc::new(Barrier::new(2));
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("db");
    let handles: Vec<_> = (0..2)
        .map(|n| {
            let barrier = barrier.clone();
            let path = path.clone();
            let req = req.clone();
            std::thread::spawn(move || {
                let mut store = fixture(&path, noko_redact::Redactor::new());
                barrier.wait();
                store
                    .resolve_escalation(
                        req.drone,
                        req.attempt,
                        &req.request_id,
                        EscalationAnswer::OptionId(n.to_string()),
                    )
                    .unwrap()
                    .is_some()
            })
        })
        .collect();
    assert_eq!(
        handles
            .into_iter()
            .map(|h| h.join().unwrap())
            .filter(|won| *won)
            .count(),
        1
    );
}
#[test]
fn new_attempt_only_from_terminal() {
    let (_dir, mut store, rec) = setup();
    assert!(
        store
            .new_attempt(
                rec.id,
                noko_orchestrator::state::RetryAuthorization::Authorized
            )
            .is_err()
    );
    event(&mut store, &rec, DroneEvent::FailError);
    assert!(
        store
            .new_attempt(rec.id, noko_orchestrator::state::RetryAuthorization::Denied)
            .is_err()
    );
    let next = store
        .new_attempt(
            rec.id,
            noko_orchestrator::state::RetryAuthorization::Authorized,
        )
        .unwrap();
    assert_eq!(next.state, DroneState::Queued);
    assert_eq!(u64::from(next.attempt), 2);
}
#[test]
fn receipt_json_within_256_bytes() {
    let receipt = DroneCompletionReceipt {
        drone_id: uuid::Uuid::now_v7().try_into().unwrap(),
        topic: format!("topic:{}", "a".repeat(63)).parse().unwrap(),
        status: DroneTerminalStatus::FailedStalled,
        exit_code: Some(i32::MIN),
        steps_completed: u32::MAX,
        artifact_count: u32::MAX,
        output_ref: uuid::Uuid::now_v7().try_into().unwrap(),
    };
    let json = receipt.to_bounded_json().unwrap();
    assert!(json.len() <= 256);
    assert_eq!(
        serde_json::from_str::<DroneCompletionReceipt>(&json).unwrap(),
        receipt
    );
}
#[test]
fn escalation_text_redacted() {
    let dir = tempfile::tempdir().unwrap();
    let mut redactor = noko_redact::Redactor::new();
    redactor.register_secret("secret-value");
    let mut store = fixture(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("db"),
        redactor,
    );
    let rec = record();
    store.create(&rec).unwrap();
    let req = escalation(&rec);
    store.create_escalation(&req).unwrap();
    let saved = store
        .get_escalation(rec.id, rec.attempt, &req.request_id)
        .unwrap()
        .unwrap();
    let json = serde_json::to_string(&saved).unwrap();
    assert!(!json.contains("secret-value"));
    assert!(json.contains("[REDACTED]"));
    let mut permission = req.clone();
    permission.request_id = "request-2".parse().unwrap();
    permission.kind = EscalationKind::Permission {
        action_summary: "secret-value".into(),
    };
    store.create_escalation(&permission).unwrap();
    let saved = store
        .get_escalation(rec.id, rec.attempt, &permission.request_id)
        .unwrap()
        .unwrap();
    assert!(
        !serde_json::to_string(&saved)
            .unwrap()
            .contains("secret-value")
    );
    let answered = store
        .resolve_escalation(
            rec.id,
            rec.attempt,
            &permission.request_id,
            EscalationAnswer::Text("secret-value".into()),
        )
        .unwrap()
        .unwrap();
    let json = serde_json::to_string(&answered).unwrap();
    assert!(!json.contains("secret-value"));
    assert!(json.contains("[REDACTED]"));
    let persisted = store
        .get_escalation(rec.id, rec.attempt, &permission.request_id)
        .unwrap()
        .unwrap();
    assert_eq!(persisted, answered);
}
