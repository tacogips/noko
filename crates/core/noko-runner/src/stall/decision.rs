//! Pure D18 stall recovery decisions.

use noko_workflow::model::policy::{ResolvedStallPolicy, StallStrategy};

/// Action selected for the current stall recovery state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StallAction {
    None,
    ResetNudges,
    Nudge,
    Rerun,
    HandoverRestart,
    FailStalled,
}

/// Observed progress and recovery charges for one attempt.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct StallState {
    pub idle_seconds: u64,
    pub idle_since_last_nudge_seconds: u64,
    pub consecutive_nudges: u32,
    pub handover_restarts: u32,
    pub supports_follow_up: bool,
    pub progress_since_last_nudge: bool,
}

/// Select the next action, preserving threshold and grace before escalation.
#[must_use]
pub fn decide_stall_action(cfg: &ResolvedStallPolicy, state: &StallState) -> StallAction {
    if !cfg.enabled {
        return StallAction::None;
    }
    if state.consecutive_nudges > 0 {
        if state.progress_since_last_nudge {
            return StallAction::ResetNudges;
        }
        if state.idle_since_last_nudge_seconds < cfg.nudge_grace_seconds {
            return StallAction::None;
        }
    } else if state.idle_seconds < cfg.stall_threshold_seconds {
        return StallAction::None;
    }

    if cfg.strategy == StallStrategy::Nudge
        && state.supports_follow_up
        && state.consecutive_nudges < cfg.max_nudges
    {
        StallAction::Nudge
    } else if state.handover_restarts >= cfg.max_handover_restarts {
        StallAction::FailStalled
    } else if state.consecutive_nudges > 0 {
        StallAction::HandoverRestart
    } else {
        StallAction::Rerun
    }
}

/// Resolve a failed or timed-out follow-up using progress seen during delivery.
#[must_use]
pub fn decide_delivery_failure_action(
    cfg: &ResolvedStallPolicy,
    state: &StallState,
    progressed_during_send: bool,
) -> StallAction {
    if progressed_during_send {
        StallAction::ResetNudges
    } else if state.handover_restarts >= cfg.max_handover_restarts {
        StallAction::FailStalled
    } else if state.consecutive_nudges > 0 {
        StallAction::HandoverRestart
    } else {
        StallAction::Rerun
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_workflow::model::policy::resolve_stall_recovery;

    #[test]
    fn decisions_respect_guards_and_escalation() {
        let mut cfg = resolve_stall_recovery(None, None, None, None);
        cfg.enabled = true;
        let mut state = StallState {
            idle_seconds: cfg.stall_threshold_seconds - 1,
            handover_restarts: cfg.max_handover_restarts,
            supports_follow_up: true,
            ..StallState::default()
        };
        assert_eq!(decide_stall_action(&cfg, &state), StallAction::None);
        state.idle_seconds += 1;
        assert_eq!(decide_stall_action(&cfg, &state), StallAction::Nudge);
        state.consecutive_nudges = cfg.max_nudges;
        state.idle_since_last_nudge_seconds = cfg.nudge_grace_seconds - 1;
        assert_eq!(decide_stall_action(&cfg, &state), StallAction::None);
        state.idle_since_last_nudge_seconds += 1;
        assert_eq!(decide_stall_action(&cfg, &state), StallAction::FailStalled);
        state.handover_restarts -= 1;
        assert_eq!(
            decide_stall_action(&cfg, &state),
            StallAction::HandoverRestart
        );
        state.progress_since_last_nudge = true;
        assert_eq!(decide_stall_action(&cfg, &state), StallAction::ResetNudges);
        cfg.enabled = false;
        assert_eq!(decide_stall_action(&cfg, &state), StallAction::None);
    }

    #[test]
    fn delivery_progress_wins_over_exhaustion() {
        let cfg = resolve_stall_recovery(None, None, None, None);
        let mut state = StallState {
            handover_restarts: cfg.max_handover_restarts,
            consecutive_nudges: 1,
            ..StallState::default()
        };
        assert_eq!(
            decide_delivery_failure_action(&cfg, &state, true),
            StallAction::ResetNudges
        );
        assert_eq!(
            decide_delivery_failure_action(&cfg, &state, false),
            StallAction::FailStalled
        );
        state.handover_restarts -= 1;
        assert_eq!(
            decide_delivery_failure_action(&cfg, &state, false),
            StallAction::HandoverRestart
        );
        state.consecutive_nudges = 0;
        assert_eq!(
            decide_delivery_failure_action(&cfg, &state, false),
            StallAction::Rerun
        );
    }
}
