#![forbid(unsafe_code)]

pub use noko_plugin_apple_core::AppleWriteFailure;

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

/// Evidence reported for an unsuccessful write.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WriteOutcomeMeta {
    pub write_outcome: &'static str,
    pub retry_safe: &'static str,
    pub write_attempts: u32,
}

/// Execute a write, replaying only when the caller supplies transport proof.
pub async fn execute_write_with_retry<T, F, Fut>(
    policy: &noko_plugin_apple_config::WriteRetry,
    mut operation: F,
) -> Result<T, (noko_plugin_apple_core::AppleError, WriteOutcomeMeta)>
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<
            Output = Result<T, (noko_plugin_apple_core::AppleError, AppleWriteFailure)>,
        >,
{
    let deadline =
        tokio::time::Instant::now() + std::time::Duration::from_secs(policy.deadline_secs);
    let mut retries = 0u32;
    loop {
        match operation().await {
            Ok(value) => return Ok(value),
            Err((error, failure)) => {
                let delay = std::time::Duration::from_secs(apple_retry_delay(
                    policy.initial_delay_secs,
                    retries,
                ));
                let state = AppleWriteState {
                    retries,
                    max_retries: policy.max_retries,
                    deadline_exceeded: tokio::time::Instant::now()
                        .checked_add(delay)
                        .is_none_or(|next| next > deadline),
                };
                match decide_apple_write_retry(failure, state) {
                    AppleWriteDecision::Retry => {
                        retries += 1;
                        tokio::time::sleep(delay).await;
                    }
                    decision => {
                        let meta = WriteOutcomeMeta {
                            write_outcome: if decision == AppleWriteDecision::StopUnknown {
                                "unknown"
                            } else {
                                "notDispatched"
                            },
                            retry_safe: "false",
                            write_attempts: retries.saturating_add(1),
                        };
                        let error = error
                            .with_detail("writeOutcome", meta.write_outcome)
                            .with_detail("retrySafe", meta.retry_safe)
                            .with_detail("writeAttempts", meta.write_attempts.to_string());
                        return Err((error, meta));
                    }
                }
            }
        }
    }
}

#[must_use]
pub const fn should_retry_readback(code: noko_plugin_apple_core::ErrorCode) -> bool {
    matches!(
        code,
        noko_plugin_apple_core::ErrorCode::Timeout
            | noko_plugin_apple_core::ErrorCode::AppUnavailable
            | noko_plugin_apple_core::ErrorCode::AppleEventTimeout
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    #[tokio::test]
    async fn unknown_outcome_is_never_replayed() {
        let mut attempts = 0;
        let result: Result<(), _> = execute_write_with_retry(&Default::default(), || {
            attempts += 1;
            async {
                Err((
                    noko_plugin_apple_core::AppleError::NativeFailure,
                    AppleWriteFailure {
                        definitely_not_dispatched: false,
                        transient: true,
                    },
                ))
            }
        })
        .await;
        let (_, meta) = result.unwrap_err();
        assert_eq!(attempts, 1);
        assert_eq!(meta.write_outcome, "unknown");
        assert_eq!(meta.retry_safe, "false");
        assert_eq!(meta.write_attempts, 1);
    }

    #[tokio::test]
    async fn proven_transient_failure_retries_within_budget() {
        let policy = noko_plugin_apple_config::WriteRetry {
            max_retries: 1,
            initial_delay_secs: 0,
            deadline_secs: 30,
        };
        let mut attempts = 0;
        let result = execute_write_with_retry(&policy, || {
            attempts += 1;
            let current = attempts;
            async move {
                if current == 1 {
                    Err((
                        noko_plugin_apple_core::AppleError::NativeFailure,
                        AppleWriteFailure {
                            definitely_not_dispatched: true,
                            transient: true,
                        },
                    ))
                } else {
                    Ok(())
                }
            }
        })
        .await;
        assert!(result.is_ok());
        assert_eq!(attempts, 2);
        use noko_plugin_apple_core::ErrorCode;
        assert!(should_retry_readback(ErrorCode::Timeout));
        assert!(should_retry_readback(ErrorCode::AppUnavailable));
        assert!(should_retry_readback(ErrorCode::AppleEventTimeout));
        assert!(!should_retry_readback(ErrorCode::NativeFailure));
    }

    #[tokio::test]
    async fn unknown_write_failures_never_retry_and_are_annotated() {
        use noko_plugin_apple_core::{AppleError, ErrorCode};
        for code in [
            ErrorCode::AppleEventTimeout,
            ErrorCode::Timeout,
            ErrorCode::AppUnavailable,
        ] {
            let mut attempts = 0;
            let policy = noko_plugin_apple_config::WriteRetry {
                max_retries: 3,
                initial_delay_secs: 0,
                deadline_secs: 30,
            };
            let result: Result<(), _> = execute_write_with_retry(&policy, || {
                attempts += 1;
                async move {
                    Err((
                        AppleError::coded(code, "write failed"),
                        AppleWriteFailure {
                            definitely_not_dispatched: false,
                            transient: true,
                        },
                    ))
                }
            })
            .await;
            let (error, meta) = result.unwrap_err();
            assert_eq!(attempts, 1);
            assert_eq!(meta.write_attempts, 1);
            assert_eq!(meta.write_outcome, "unknown");
            assert_eq!(meta.retry_safe, "false");
            let AppleError::Coded { details, .. } = error else {
                panic!("expected structured error")
            };
            assert_eq!(
                details.get("writeOutcome").map(String::as_str),
                Some("unknown")
            );
            assert_eq!(details.get("retrySafe").map(String::as_str), Some("false"));
            assert_eq!(details.get("writeAttempts").map(String::as_str), Some("1"));
        }
    }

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
