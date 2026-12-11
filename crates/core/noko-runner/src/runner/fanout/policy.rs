//! Pure classification and settlement of fanout branch outcomes.

use noko_session::{FailureKind, SessionStatus};
use noko_workflow::fanout::FanoutFailurePolicy;
use serde_json::Value;

/// A branch outcome paired with its position in the input wave.
#[derive(Debug, Clone, PartialEq)]
pub struct BranchOutcome {
    pub index: usize,
    pub status: SessionStatus,
    pub failure_kind: Option<FailureKind>,
    pub output: Option<Value>,
}

/// The disposition of a branch before a join is considered.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BranchDisposition {
    Pending,
    Resumable,
    Completed,
    Failed,
}

/// Classify resumable statuses before considering terminal failure.
#[must_use]
pub fn classify(outcome: &BranchOutcome) -> BranchDisposition {
    match outcome.status {
        SessionStatus::Suspended => BranchDisposition::Resumable,
        SessionStatus::Failed if outcome.failure_kind == Some(FailureKind::MaxStepsExceeded) => {
            BranchDisposition::Resumable
        }
        SessionStatus::Completed => BranchDisposition::Completed,
        SessionStatus::Failed | SessionStatus::Cancelled => BranchDisposition::Failed,
        SessionStatus::Created | SessionStatus::Running => BranchDisposition::Pending,
    }
}

/// A pure join decision. Branches are always sorted by input index.
#[derive(Debug, Clone, PartialEq)]
pub enum JoinDecision {
    Pending,
    Succeeded {
        completed: Vec<BranchOutcome>,
        failed: Vec<BranchOutcome>,
    },
    Failed {
        completed: Vec<BranchOutcome>,
        failed: Vec<BranchOutcome>,
    },
}

/// Decide a join without counting a resumable branch as a failure.
#[must_use]
pub fn settle(policy: FanoutFailurePolicy, outcomes: &[BranchOutcome]) -> JoinDecision {
    let mut completed = Vec::new();
    let mut failed = Vec::new();
    let mut pending = false;
    for outcome in outcomes {
        match classify(outcome) {
            BranchDisposition::Completed => completed.push(outcome.clone()),
            BranchDisposition::Failed => failed.push(outcome.clone()),
            BranchDisposition::Pending | BranchDisposition::Resumable => pending = true,
        }
    }
    completed.sort_by_key(|branch| branch.index);
    failed.sort_by_key(|branch| branch.index);
    if pending {
        return JoinDecision::Pending;
    }
    let fails = match policy {
        FanoutFailurePolicy::FailFast | FanoutFailurePolicy::CollectAll => !failed.is_empty(),
        FanoutFailurePolicy::CollectPartial => completed.is_empty(),
    };
    if fails {
        JoinDecision::Failed { completed, failed }
    } else {
        JoinDecision::Succeeded { completed, failed }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn branch(
        index: usize,
        status: SessionStatus,
        failure_kind: Option<FailureKind>,
    ) -> BranchOutcome {
        BranchOutcome {
            index,
            status,
            failure_kind,
            output: None,
        }
    }

    #[test]
    fn partial_and_all_apply_failure_policy_and_input_order() {
        let outcomes = [
            branch(2, SessionStatus::Completed, None),
            branch(1, SessionStatus::Failed, Some(FailureKind::AdapterFailure)),
            branch(0, SessionStatus::Completed, None),
        ];
        let JoinDecision::Succeeded { completed, failed } =
            settle(FanoutFailurePolicy::CollectPartial, &outcomes)
        else {
            panic!("expected partial success")
        };
        assert_eq!(
            completed.iter().map(|b| b.index).collect::<Vec<_>>(),
            [0, 2]
        );
        assert_eq!(failed[0].index, 1);
        assert!(matches!(
            settle(FanoutFailurePolicy::CollectAll, &outcomes),
            JoinDecision::Failed { .. }
        ));
        assert!(matches!(
            settle(FanoutFailurePolicy::FailFast, &outcomes),
            JoinDecision::Failed { .. }
        ));
        assert!(matches!(
            settle(FanoutFailurePolicy::CollectPartial, &outcomes[1..2]),
            JoinDecision::Failed { .. }
        ));
    }

    #[test]
    fn empty_partial_wave_fails() {
        assert!(matches!(
            settle(FanoutFailurePolicy::CollectPartial, &[]),
            JoinDecision::Failed { .. }
        ));
    }

    #[test]
    fn resumable_statuses_remain_pending_for_all_policies() {
        for policy in [
            FanoutFailurePolicy::FailFast,
            FanoutFailurePolicy::CollectAll,
            FanoutFailurePolicy::CollectPartial,
        ] {
            for outcome in [
                branch(0, SessionStatus::Suspended, None),
                branch(
                    0,
                    SessionStatus::Failed,
                    Some(FailureKind::MaxStepsExceeded),
                ),
            ] {
                assert_eq!(classify(&outcome), BranchDisposition::Resumable);
                assert_eq!(settle(policy, &[outcome]), JoinDecision::Pending);
            }
        }
    }
}
