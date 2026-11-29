use chrono::{TimeZone, Utc};
use noko_work::{
    decide::{
        applier::apply_decision,
        completion::{CompletionVerdict, UnmetRequirement},
    },
    enums::TaskState,
    error::ApplicationError,
    ids::{DecisionId, HandoverId, IntentId, TaskId},
    records::{Decision, DecisionKind, DecisionProducer},
    task::Task,
};

fn task() -> Task {
    Task::new(
        TaskId::new("task-1").unwrap(),
        IntentId::new("intent-1").unwrap(),
        "title".into(),
        "instruction".into(),
    )
}
fn decision(kind: DecisionKind) -> Decision {
    Decision {
        id: DecisionId::new("decision-1").unwrap(),
        task_id: TaskId::new("task-1").unwrap(),
        attempt_id: None,
        producer: DecisionProducer::Human,
        kind,
        reason: String::new(),
        caused_by: vec![],
        created_at: Utc.timestamp_opt(0, 0).single().unwrap(),
    }
}
#[test]
fn reject_terminal_mismatch_and_handover() {
    let mut task = task();
    task.state = TaskState::Succeeded;
    assert_eq!(
        apply_decision(
            &decision(DecisionKind::Cancel),
            &task,
            None,
            &CompletionVerdict::Satisfied
        ),
        Err(ApplicationError::TerminalTask)
    );
    task.state = TaskState::Draft;
    let mut wrong = decision(DecisionKind::Cancel);
    wrong.task_id = TaskId::new("task-2").unwrap();
    assert_eq!(
        apply_decision(&wrong, &task, None, &CompletionVerdict::Satisfied),
        Err(ApplicationError::IdentifierMismatch)
    );
    let answer = decision(DecisionKind::Answer {
        handover_id: HandoverId::new("handover-1").unwrap(),
        question_id: "q".into(),
        answer: serde_json::json!({}),
    });
    assert_eq!(
        apply_decision(&answer, &task, None, &CompletionVerdict::Satisfied),
        Err(ApplicationError::RequiresHandoverTransaction)
    );
}
#[test]
fn human_acceptance_only_overrides_human_requirement() {
    let task = task();
    let human_only = CompletionVerdict::Unmet(vec![UnmetRequirement::HumanAcceptRequired]);
    assert_eq!(
        apply_decision(&decision(DecisionKind::Accept), &task, None, &human_only)
            .unwrap()
            .state,
        TaskState::Succeeded
    );
    let mut system = decision(DecisionKind::Accept);
    system.producer = DecisionProducer::System;
    assert_eq!(
        apply_decision(&system, &task, None, &human_only),
        Err(ApplicationError::CompletionUnmet)
    );
    let unmet = CompletionVerdict::Unmet(vec![UnmetRequirement::AcceptanceNotMet]);
    assert_eq!(
        apply_decision(&decision(DecisionKind::Accept), &task, None, &unmet),
        Err(ApplicationError::CompletionUnmet)
    );
}
