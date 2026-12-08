use chrono::{TimeZone, Utc};
use noko_routine::{
    OverlapDecision as D, OverlapPolicy as P, OverlapSettings, OverlapSource as S, OverlapState,
    RoutineError, RoutineFilter, RoutineRecord, RoutineStatus, record_run_completion,
    resolve_overlap,
};
use proptest::prelude::*;

fn settings(policy: &str, queue: Option<i64>, concurrent: Option<i64>) -> OverlapSettings {
    OverlapSettings {
        policy: Some(policy.into()),
        max_queued_runs: queue,
        max_concurrent_runs: concurrent,
    }
}

#[test]
fn serde_policies_and_selection() {
    for (policy, value) in [
        (P::Skip, "skip"),
        (P::CancelRunning, "cancelRunning"),
        (P::Queue, "queue"),
        (P::Concurrent, "concurrent"),
    ] {
        let json = format!("\"{value}\"");
        assert_eq!(serde_json::to_string(&policy).unwrap(), json);
        assert_eq!(serde_json::from_str::<P>(&json).unwrap(), policy);
    }
    assert_eq!(resolve_overlap(None, None).unwrap().policy, P::Skip);
    assert_eq!(resolve_overlap(None, None).unwrap().source, S::Default);
    let binding = settings("skip", Some(3), None);
    let workflow = settings("queue", Some(9), None);
    let result = resolve_overlap(Some(&binding), Some(&workflow)).unwrap();
    assert_eq!(
        (result.policy, result.source, result.max_queued_runs),
        (P::Skip, S::Binding, None)
    );
    let empty = OverlapSettings::default();
    assert_eq!(
        resolve_overlap(Some(&empty), Some(&workflow))
            .unwrap()
            .source,
        S::Workflow
    );
    assert_eq!(
        resolve_overlap(None, Some(&settings("queue", None, None)))
            .unwrap()
            .max_queued_runs,
        Some(1)
    );
    for invalid in ["", "bogus", "cancel_running"] {
        assert_eq!(
            resolve_overlap(Some(&settings(invalid, None, None)), None),
            Err(RoutineError::InvalidPolicy(invalid.into()))
        );
    }
}

#[test]
fn caps_validate_even_if_irrelevant() {
    for n in [-1, 0, i64::from(u32::MAX) + 1] {
        assert_eq!(
            resolve_overlap(Some(&settings("skip", Some(n), None)), None),
            Err(RoutineError::InvalidMaxQueuedRuns(n))
        );
        assert_eq!(
            resolve_overlap(Some(&settings("skip", None, Some(n))), None),
            Err(RoutineError::InvalidMaxConcurrentRuns(n))
        );
    }
    let r = resolve_overlap(
        Some(&settings("concurrent", None, Some(i64::from(u32::MAX)))),
        None,
    )
    .unwrap();
    assert_eq!(r.max_concurrent_runs, Some(u32::MAX));
}

#[test]
fn admission_and_completion() {
    let queue = resolve_overlap(Some(&settings("queue", Some(1), None)), None).unwrap();
    let mut state = OverlapState::default();
    assert_eq!(state.admit(&queue), D::StartNow);
    assert_eq!(state.admit(&queue), D::Enqueue);
    assert_eq!(state.admit(&queue), D::RejectQueueFull);
    assert!(state.complete_one(&queue));
    assert_eq!(
        state,
        OverlapState {
            active: 1,
            queued: 0
        }
    );
    assert!(!state.complete_one(&queue));
    assert!(!state.complete_one(&queue));
    let skip = resolve_overlap(None, None).unwrap();
    assert_eq!(state.admit(&skip), D::StartNow);
    assert_eq!(state.admit(&skip), D::SkipRun);
    let cancel = resolve_overlap(Some(&settings("cancelRunning", None, None)), None).unwrap();
    assert_eq!(state.admit(&cancel), D::CancelAndStart);
    let concurrent = resolve_overlap(Some(&settings("concurrent", None, Some(2))), None).unwrap();
    assert_eq!(state.admit(&concurrent), D::StartNow);
    assert_eq!(state.admit(&concurrent), D::SkipRun);
    let uncapped = resolve_overlap(Some(&settings("concurrent", None, None)), None).unwrap();
    state.active = u32::MAX;
    assert_eq!(state.admit(&uncapped), D::StartNow);
    assert_eq!(state.active, u32::MAX);
}

proptest! {
    #[test]
    fn state_invariants(policy in 0u8..4, cap in 1u32..20, steps in prop::collection::vec(any::<bool>(), 0..200)) {
        let r = match policy {
            0 => resolve_overlap(None, None).unwrap(),
            1 => resolve_overlap(Some(&settings("cancelRunning", None, None)), None).unwrap(),
            2 => resolve_overlap(Some(&settings("queue", Some(i64::from(cap)), None)), None).unwrap(),
            _ => resolve_overlap(Some(&settings("concurrent", None, Some(i64::from(cap)))), None).unwrap(),
        };
        let mut state = OverlapState::default();
        for admit in steps {
            if admit { state.admit(&r); } else {
                let before = state;
                let promoted = state.complete_one(&r);
                if before.active > 0 && before.queued > 0 {
                    prop_assert!(promoted);
                    prop_assert_eq!(state.active, before.active);
                    prop_assert_eq!(state.queued, before.queued - 1);
                }
            }
            let max_active = if policy == 3 { cap } else { 1 };
            let max_queue = if policy == 2 { cap } else { 0 };
            prop_assert!(state.active <= max_active);
            prop_assert!(state.queued <= max_queue);
        }
    }
}

#[test]
fn record_and_filter() {
    let t0 = Utc.timestamp_opt(10, 0).single().unwrap();
    let t1 = Utc.timestamp_opt(20, 0).single().unwrap();
    let mut record = RoutineRecord {
        id: "id".into(),
        name: "name".into(),
        task: "task".into(),
        schedule: "schedule".into(),
        workflow: "workflow".into(),
        bot_id: None,
        remote: None,
        completion_criteria: None,
        timezone: None,
        deactivate_workflow_on_completion: false,
        overlap: None,
        instruction: None,
        status: RoutineStatus::Active,
        completed_at: None,
        completion_note: None,
        last_run_at: None,
        run_count: 0,
        created_at: t0,
        updated_at: t0,
    };
    record_run_completion(&mut record, t1);
    record_run_completion(&mut record, t0);
    assert_eq!(record.last_run_at, Some(t1));
    assert_eq!(record.run_count, 2);
    record.run_count = u64::MAX;
    record_run_completion(&mut record, t0);
    assert_eq!(record.run_count, u64::MAX);
    let serialized = serde_json::to_string(&record).unwrap();
    assert_eq!(
        serde_json::from_str::<RoutineRecord>(&serialized).unwrap(),
        record
    );
    for limit in [0, 1001] {
        assert_eq!(
            RoutineFilter {
                status: None,
                workflow: None,
                limit: Some(limit)
            }
            .validate(),
            Err(RoutineError::InvalidLimit(limit))
        );
    }
    for limit in [1, 1000] {
        assert!(
            RoutineFilter {
                status: None,
                workflow: None,
                limit: Some(limit)
            }
            .validate()
            .is_ok()
        );
    }
    assert!(RoutineFilter::default().validate().is_ok());
}

fn caps(queue: Option<i64>, concurrent: Option<i64>) -> OverlapSettings {
    OverlapSettings {
        policy: None,
        max_queued_runs: queue,
        max_concurrent_runs: concurrent,
    }
}

#[test]
fn binding_caps_without_a_policy_override_the_workflow_caps() {
    let queue = settings("queue", Some(9), None);
    let r = resolve_overlap(Some(&caps(Some(3), None)), Some(&queue)).unwrap();
    assert_eq!(
        (r.policy, r.source, r.max_queued_runs),
        (P::Queue, S::Workflow, Some(3))
    );
    let concurrent = settings("concurrent", None, None);
    let r = resolve_overlap(Some(&caps(None, Some(2))), Some(&concurrent)).unwrap();
    assert_eq!(
        (r.policy, r.source, r.max_concurrent_runs),
        (P::Concurrent, S::Workflow, Some(2))
    );
    // A limit the binding leaves unset still comes from the workflow.
    let r = resolve_overlap(Some(&caps(None, Some(2))), Some(&queue)).unwrap();
    assert_eq!(r.max_queued_runs, Some(9));
    // With no policy anywhere the default skips, where limits do not apply.
    let r = resolve_overlap(Some(&caps(Some(3), Some(2))), None).unwrap();
    assert_eq!(
        (r.policy, r.source, r.max_queued_runs, r.max_concurrent_runs),
        (P::Skip, S::Default, None, None)
    );
}

#[test]
fn binding_caps_without_a_policy_are_validated() {
    let queue = settings("queue", Some(9), None);
    for workflow in [Some(&queue), None] {
        assert_eq!(
            resolve_overlap(Some(&caps(Some(-1), None)), workflow),
            Err(RoutineError::InvalidMaxQueuedRuns(-1))
        );
        assert_eq!(
            resolve_overlap(Some(&caps(None, Some(0))), workflow),
            Err(RoutineError::InvalidMaxConcurrentRuns(0))
        );
    }
}

#[test]
fn binding_with_a_policy_does_not_inherit_workflow_caps() {
    let binding = settings("queue", None, None);
    let workflow = settings("queue", Some(9), None);
    let r = resolve_overlap(Some(&binding), Some(&workflow)).unwrap();
    assert_eq!((r.source, r.max_queued_runs), (S::Binding, Some(1)));
}
