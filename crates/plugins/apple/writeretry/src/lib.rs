#![forbid(unsafe_code)]

/// Proof available about a failed write.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AppleWriteFailure {
    pub definitely_not_dispatched: bool,
    pub transient: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AppleWriteState {
    pub retries: u32,
    pub max_retries: u32,
    pub deadline_exceeded: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppleWriteDecision {
    Retry,
    StopFailed,
    StopUnknown,
}

/// Never replay a write unless transport proves it was not dispatched.
#[must_use]
pub fn decide_apple_write_retry(
    failure: AppleWriteFailure,
    state: AppleWriteState,
) -> AppleWriteDecision {
    if !failure.definitely_not_dispatched {
        AppleWriteDecision::StopUnknown
    } else if failure.transient && state.retries < state.max_retries && !state.deadline_exceeded {
        AppleWriteDecision::Retry
    } else {
        AppleWriteDecision::StopFailed
    }
}

/// Retry delay in seconds, capped at one minute without arithmetic overflow.
#[must_use]
pub fn apple_retry_delay(initial: u64, attempt: u32) -> u64 {
    initial.saturating_mul(1_u64 << attempt.min(5)).min(60)
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn retry_requires_proof(proof: bool, transient: bool, retries: u32, max_retries: u32, deadline_exceeded: bool) {
            let failure = AppleWriteFailure { definitely_not_dispatched: proof, transient };
            let state = AppleWriteState { retries, max_retries, deadline_exceeded };
            let decision = decide_apple_write_retry(failure, state);
            if !proof { prop_assert_eq!(decision, AppleWriteDecision::StopUnknown); }
            if decision == AppleWriteDecision::Retry {
                prop_assert!(proof && transient && retries < max_retries && !deadline_exceeded);
            }
        }
        #[test]
        fn delay_is_bounded(initial: u64, attempt: u32) {
            prop_assert!(apple_retry_delay(initial, attempt) <= 60);
        }
    }
}
