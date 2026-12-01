//! Structured supervision of one monitored attempt.

use std::{future::Future, sync::Arc, time::Duration};

use noko_clock::{Clock, InstantUtc};
use tokio::task::{JoinError, JoinSet};
use tokio_util::sync::CancellationToken;

use crate::{
    dispatch::{AttemptExecutionContext, LegacyTeardownPolicy},
    supervisor::{RaceOutcome, resolve_outcome_race},
};

/// Result of one supervised attempt; only a proved stop permits replacement.
pub struct AttemptResult<T> {
    pub outcome: RaceOutcome,
    pub completion: Option<Result<T, JoinError>>,
    pub replacement_allowed: bool,
    pub teardown: TeardownResult,
}

/// Whether an interrupted attempt was proved stopped within its teardown budget.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TeardownResult {
    NotRequired,
    Verified,
    Unverified,
}

/// Teardown proof policy and maximum time allowed to obtain proof.
pub struct TeardownOptions {
    pub policy: LegacyTeardownPolicy,
    pub timeout: Duration,
}

/// Supervise one owned task. This function does not itself retry or start a watchdog.
/// Monitored work must obey the adapter contract and resolve after cancellation.
pub async fn supervise_attempt<T, F>(
    clock: Arc<dyn Clock>,
    parent: CancellationToken,
    ctx: AttemptExecutionContext,
    deadline: Option<InstantUtc>,
    watchdog_claim: CancellationToken,
    teardown: TeardownOptions,
    work: F,
) -> AttemptResult<T>
where
    T: Send + 'static,
    F: Future<Output = T> + Send + 'static,
{
    let mut tasks = JoinSet::new();
    tasks.spawn(work);
    let mut completed = None;
    tokio::select! {
        biased;
        () = parent.cancelled() => {},
        () = async {
            if let Some(deadline) = deadline { clock.sleep_until(deadline).await; }
            else { std::future::pending::<()>().await; }
        } => {},
        result = tasks.join_next() => { completed = result; },
        () = watchdog_claim.cancelled() => {},
    }
    if completed.is_none() {
        completed = tasks.try_join_next();
    }
    let deadline_expired = deadline.is_some_and(|limit| clock.now() >= limit);
    let outcome = resolve_outcome_race(
        parent.is_cancelled(),
        deadline_expired,
        completed.is_some(),
        watchdog_claim.is_cancelled(),
    );
    if outcome == RaceOutcome::NormalCompletion {
        return AttemptResult {
            outcome,
            completion: completed,
            replacement_allowed: false,
            teardown: TeardownResult::NotRequired,
        };
    }

    ctx.cancel.cancel();
    // Existing routes keep their established cancellation and cleanup ordering.
    // In particular, monitored work must finish before its external stop hook runs.
    // A bounded return requires a durable owner fence, which this entry point lacks.
    let mut proof_verified = false;
    let replacement_allowed = match teardown.policy {
        LegacyTeardownPolicy::Monitored => {
            if completed.is_none() {
                completed = tasks.join_next().await;
            }
            completed.as_ref().is_some_and(Result::is_ok)
        }
        LegacyTeardownPolicy::MonitoredVerifiedBy(hook) => {
            if completed.is_none() {
                completed = tasks.join_next().await;
            }
            if completed.as_ref().is_some_and(Result::is_ok) {
                proof_verified = tokio::select! {
                    biased;
                    result = hook.stop_and_wait(&ctx) => result.is_ok(),
                    () = clock.sleep(teardown.timeout) => false,
                };
                proof_verified
            } else {
                false
            }
        }
        LegacyTeardownPolicy::Unverified => {
            tasks.abort_all();
            if completed.is_none() {
                completed = tasks.join_next().await;
            }
            false
        }
        LegacyTeardownPolicy::VerifiedBy(hook) => {
            let proved = tokio::select! {
                biased;
                result = hook.stop_and_wait(&ctx) => result.is_ok(),
                () = clock.sleep(teardown.timeout) => false,
            };
            tasks.abort_all();
            if completed.is_none() {
                completed = tasks.join_next().await;
            }
            proof_verified = proved;
            proved
        }
    };
    while tasks.join_next().await.is_some() {}
    AttemptResult {
        outcome,
        completion: completed,
        replacement_allowed: replacement_allowed && outcome != RaceOutcome::ParentCancel,
        teardown: if proof_verified {
            TeardownResult::Verified
        } else {
            TeardownResult::Unverified
        },
    }
}

/// Obtain explicit proof after an adapter fails during normal completion.
pub(crate) async fn verify_failed_completion<T, E>(
    result: &mut AttemptResult<Result<T, E>>,
    policy: &LegacyTeardownPolicy,
    clock: &dyn Clock,
    ctx: &AttemptExecutionContext,
    timeout: Duration,
) {
    if result.outcome != RaceOutcome::NormalCompletion
        || matches!(&result.completion, Some(Ok(Ok(_))))
    {
        return;
    }
    if let LegacyTeardownPolicy::VerifiedBy(hook)
    | LegacyTeardownPolicy::MonitoredVerifiedBy(hook) = policy
    {
        result.teardown = if tokio::select! {
            biased;
            proof = hook.stop_and_wait(ctx) => proof.is_ok(),
            () = clock.sleep(timeout) => false,
        } {
            TeardownResult::Verified
        } else {
            TeardownResult::Unverified
        };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dispatch::{AttemptEventSink, ObservedBackendEvent};
    use noko_clock::FakeClock;
    use noko_session::{AdapterFuture, ExecutionId, SessionEnvelope, SessionId, StepEnvelope};
    use noko_workflow::model::StepId;

    struct Sink;
    impl AttemptEventSink for Sink {
        fn on_event(&self, _: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
            Box::pin(async { Ok(()) })
        }
    }
    fn context() -> AttemptExecutionContext {
        AttemptExecutionContext {
            session_envelope: SessionEnvelope {
                session_id: SessionId::new("s").unwrap(),
            },
            step_envelope: StepEnvelope {
                execution_id: ExecutionId::new("e").unwrap(),
                step_id: StepId::new("step").unwrap(),
            },
            cancel: CancellationToken::new(),
            teardown_timeout: std::time::Duration::from_secs(1),
            events: Arc::new(Sink),
        }
    }
    #[tokio::test]
    async fn unverified_legacy_cannot_retry_after_deadline() {
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let deadline = clock.now();
        let ctx = context();
        let cancel = ctx.cancel.clone();
        let result = supervise_attempt(
            clock,
            CancellationToken::new(),
            ctx,
            Some(deadline),
            CancellationToken::new(),
            TeardownOptions {
                policy: LegacyTeardownPolicy::Unverified,
                timeout: Duration::from_secs(1),
            },
            std::future::pending::<()>(),
        )
        .await;
        assert_eq!(result.outcome, RaceOutcome::SupervisorDeadline);
        assert!(!result.replacement_allowed);
        assert_eq!(result.teardown, TeardownResult::Unverified);
        assert!(cancel.is_cancelled());
    }
    #[tokio::test]
    async fn monitored_cleanup_is_not_aborted_by_teardown_budget() {
        let clock = Arc::new(noko_clock::SystemClock);
        let ctx = context();
        let cancel = ctx.cancel.clone();
        let result = supervise_attempt(
            clock.clone(),
            CancellationToken::new(),
            ctx,
            Some(clock.now()),
            CancellationToken::new(),
            TeardownOptions {
                policy: LegacyTeardownPolicy::Monitored,
                timeout: Duration::from_millis(1),
            },
            async move {
                cancel.cancelled().await;
                tokio::time::sleep(Duration::from_millis(20)).await;
                17
            },
        )
        .await;
        assert_eq!(result.outcome, RaceOutcome::SupervisorDeadline);
        assert_eq!(result.teardown, TeardownResult::Unverified);
        assert!(result.replacement_allowed);
        assert_eq!(result.completion.unwrap().unwrap(), 17);
    }
    #[tokio::test]
    async fn completed_work_is_returned() {
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let result = supervise_attempt(
            clock,
            CancellationToken::new(),
            context(),
            None,
            CancellationToken::new(),
            TeardownOptions {
                policy: LegacyTeardownPolicy::Monitored,
                timeout: Duration::from_secs(1),
            },
            async { 17 },
        )
        .await;
        assert_eq!(result.outcome, RaceOutcome::NormalCompletion);
        assert_eq!(result.completion.unwrap().unwrap(), 17);
        assert!(!result.replacement_allowed);
    }
    #[tokio::test]
    async fn parent_cancel_precedes_deadline() {
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let deadline = clock.now();
        let parent = CancellationToken::new();
        parent.cancel();
        let result = supervise_attempt(
            clock,
            parent,
            context(),
            Some(deadline),
            CancellationToken::new(),
            TeardownOptions {
                policy: LegacyTeardownPolicy::Unverified,
                timeout: Duration::from_secs(1),
            },
            std::future::pending::<()>(),
        )
        .await;
        assert_eq!(result.outcome, RaceOutcome::ParentCancel);
        assert!(!result.replacement_allowed);
    }

    #[tokio::test]
    async fn deadline_replacement_requires_successful_legacy_stop_proof() {
        use crate::dispatch::LegacyTeardownHook;
        use std::sync::atomic::{AtomicBool, Ordering};

        struct Hook {
            called: AtomicBool,
            succeeds: bool,
        }
        impl LegacyTeardownHook for Hook {
            fn stop_and_wait<'a>(
                &'a self,
                ctx: &'a AttemptExecutionContext,
            ) -> AdapterFuture<'a, ()> {
                Box::pin(async move {
                    assert!(ctx.cancel.is_cancelled());
                    self.called.store(true, Ordering::SeqCst);
                    if self.succeeds {
                        Ok(())
                    } else {
                        Err(noko_session::AdapterError("stop failed".into()))
                    }
                })
            }
        }
        for succeeds in [true, false] {
            let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
            let hook = Arc::new(Hook {
                called: AtomicBool::new(false),
                succeeds,
            });
            let result = supervise_attempt(
                clock.clone(),
                CancellationToken::new(),
                context(),
                Some(clock.now()),
                CancellationToken::new(),
                TeardownOptions {
                    policy: LegacyTeardownPolicy::VerifiedBy(hook.clone()),
                    timeout: Duration::from_secs(1),
                },
                std::future::pending::<()>(),
            )
            .await;
            assert_eq!(result.outcome, RaceOutcome::SupervisorDeadline);
            assert!(hook.called.load(Ordering::SeqCst));
            assert_eq!(result.replacement_allowed, succeeds);
        }
    }
    #[tokio::test]
    async fn normal_adapter_failure_requires_hook_proof() {
        use crate::dispatch::LegacyTeardownHook;
        use noko_session::AdapterError;

        struct Proof(u8);
        impl LegacyTeardownHook for Proof {
            fn stop_and_wait<'a>(
                &'a self,
                _: &'a AttemptExecutionContext,
            ) -> AdapterFuture<'a, ()> {
                Box::pin(async move {
                    match self.0 {
                        0 => Ok(()),
                        1 => Err(AdapterError("unverified".into())),
                        _ => std::future::pending().await,
                    }
                })
            }
        }
        for (mode, expected) in [
            (0, TeardownResult::Verified),
            (1, TeardownResult::Unverified),
            (2, TeardownResult::Unverified),
        ] {
            let mut tasks = JoinSet::new();
            tasks.spawn(async { Err::<(), _>(AdapterError("adapter failed".into())) });
            let mut result = AttemptResult {
                outcome: RaceOutcome::NormalCompletion,
                completion: tasks.join_next().await,
                replacement_allowed: false,
                teardown: TeardownResult::NotRequired,
            };
            verify_failed_completion(
                &mut result,
                &LegacyTeardownPolicy::MonitoredVerifiedBy(Arc::new(Proof(mode))),
                &noko_clock::SystemClock,
                &context(),
                Duration::from_millis(1),
            )
            .await;
            assert_eq!(result.teardown, expected);
        }
    }
    #[tokio::test]
    async fn watchdog_replacement_requires_explicit_monitored_proof() {
        use crate::dispatch::LegacyTeardownHook;
        use noko_session::AdapterError;

        struct Proof(bool);
        impl LegacyTeardownHook for Proof {
            fn stop_and_wait<'a>(
                &'a self,
                _: &'a AttemptExecutionContext,
            ) -> AdapterFuture<'a, ()> {
                Box::pin(async move {
                    if self.0 {
                        Ok(())
                    } else {
                        Err(AdapterError("unverified".into()))
                    }
                })
            }
        }
        for verified in [false, true] {
            let claim = CancellationToken::new();
            claim.cancel();
            let ctx = context();
            let cancel = ctx.cancel.clone();
            let result = supervise_attempt(
                Arc::new(FakeClock::new(chrono::Utc::now())),
                CancellationToken::new(),
                ctx,
                None,
                claim,
                TeardownOptions {
                    policy: LegacyTeardownPolicy::MonitoredVerifiedBy(Arc::new(Proof(verified))),
                    timeout: Duration::from_secs(1),
                },
                async move {
                    cancel.cancelled().await;
                    Err::<(), _>(AdapterError("backend error".into()))
                },
            )
            .await;
            assert_eq!(result.outcome, RaceOutcome::WatchdogClaim);
            assert_eq!(result.replacement_allowed, verified);
        }
    }
}
