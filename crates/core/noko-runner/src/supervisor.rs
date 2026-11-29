//! Outcome precedence for supervised attempts.

/// Winning outcome among the conditions visible at an attempt boundary.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RaceOutcome {
    ParentCancel,
    SupervisorDeadline,
    NormalCompletion,
    WatchdogClaim,
    Pending,
}

/// Select the highest-priority ready condition, matching the runner core model.
#[must_use]
pub fn resolve_outcome_race(
    parent_cancelled: bool,
    supervisor_expired: bool,
    normal_completed: bool,
    watchdog_claimed: bool,
) -> RaceOutcome {
    if parent_cancelled {
        RaceOutcome::ParentCancel
    } else if supervisor_expired {
        RaceOutcome::SupervisorDeadline
    } else if normal_completed {
        RaceOutcome::NormalCompletion
    } else if watchdog_claimed {
        RaceOutcome::WatchdogClaim
    } else {
        RaceOutcome::Pending
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn all_ready_combinations_follow_priority() {
        for parent in [false, true] {
            for deadline in [false, true] {
                for complete in [false, true] {
                    for watchdog in [false, true] {
                        let expected = [
                            (parent, RaceOutcome::ParentCancel),
                            (deadline, RaceOutcome::SupervisorDeadline),
                            (complete, RaceOutcome::NormalCompletion),
                            (watchdog, RaceOutcome::WatchdogClaim),
                        ]
                        .into_iter()
                        .find_map(|(ready, outcome)| ready.then_some(outcome))
                        .unwrap_or(RaceOutcome::Pending);
                        assert_eq!(
                            resolve_outcome_race(parent, deadline, complete, watchdog),
                            expected
                        );
                    }
                }
            }
        }
    }
}
