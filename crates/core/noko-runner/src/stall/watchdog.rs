//! Attempt-local watchdog claim loop; settlement belongs to the supervisor.

use super::{
    decision::{StallAction, StallState, decide_delivery_failure_action, decide_stall_action},
    progress::{ProgressBaseline, ProgressTracker, WorkspaceFingerprintProbe},
};
use noko_clock::{Clock, InstantUtc};
use noko_session::FollowUpSender;
use noko_workflow::model::policy::ResolvedStallPolicy;
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

/// Result requiring arbitration against parent cancellation, deadlines and completion.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WatchdogOutcome {
    Disabled,
    Cancelled,
    Rerun,
    /// Replace a nudged attempt, reporting its consecutive unanswered nudges.
    HandoverRestart {
        nudges: u32,
    },
    FailStalled,
}

/// Dependencies supplied per attempt; no spawned task escapes this future.
pub struct Watchdog<'a> {
    pub policy: &'a ResolvedStallPolicy,
    pub clock: Arc<dyn Clock>,
    pub progress: Arc<ProgressTracker>,
    pub follow_up: Option<&'a dyn FollowUpSender>,
    pub workspace_probe: Option<&'a dyn WorkspaceFingerprintProbe>,
    pub cancel: CancellationToken,
    pub handover_restarts: u32,
}

fn elapsed(now: InstantUtc, then: InstantUtc) -> u64 {
    u64::try_from(now.signed_duration_since(then).num_seconds()).unwrap_or(0)
}

impl Watchdog<'_> {
    /// Monitor until cancelled or a recovery claim is ready for arbitration.
    pub async fn run(&self) -> WatchdogOutcome {
        if !self.policy.enabled {
            return WatchdogOutcome::Disabled;
        }
        let interval = Duration::from_secs(self.policy.check_interval_seconds);
        let delivery_timeout = Duration::from_secs(self.policy.nudge_grace_seconds);
        let mut nudges = 0u32;
        let mut last_nudge = self.clock.now();
        let mut baseline: Option<ProgressBaseline> = None;
        loop {
            tokio::select! {
                biased;
                () = self.cancel.cancelled() => return WatchdogOutcome::Cancelled,
                () = self.clock.sleep(interval) => {}
            }
            if let Some(probe) = self.workspace_probe {
                tokio::select! {
                    biased;
                    () = self.cancel.cancelled() => return WatchdogOutcome::Cancelled,
                    () = self.progress.poll_workspace(probe, interval) => {}
                }
            }
            let snapshot = self.progress.snapshot();
            let state = StallState {
                idle_seconds: elapsed(self.clock.now(), snapshot.last_progress_at),
                idle_since_last_nudge_seconds: elapsed(self.clock.now(), last_nudge),
                consecutive_nudges: nudges,
                handover_restarts: self.handover_restarts,
                supports_follow_up: self.follow_up.is_some()
                    && snapshot.observed_backend_session_id.is_some(),
                progress_since_last_nudge: baseline
                    .as_ref()
                    .is_some_and(|value| snapshot.progressed_since(value)),
            };
            match decide_stall_action(self.policy, &state) {
                StallAction::None => (),
                StallAction::ResetNudges => {
                    nudges = 0;
                    baseline = None;
                }
                StallAction::Rerun => return WatchdogOutcome::Rerun,
                StallAction::HandoverRestart => {
                    return WatchdogOutcome::HandoverRestart { nudges };
                }
                StallAction::FailStalled => return WatchdogOutcome::FailStalled,
                StallAction::Nudge => {
                    let (Some(sender), Some(id)) = (
                        self.follow_up,
                        snapshot.observed_backend_session_id.as_ref(),
                    ) else {
                        continue;
                    };
                    let before_send = snapshot.baseline();
                    let delivery_cancel = self.cancel.child_token();
                    let workspace = async {
                        if let Some(probe) = self.workspace_probe {
                            loop {
                                self.progress.poll_workspace(probe, interval).await;
                                self.clock.sleep(interval).await;
                            }
                        } else {
                            std::future::pending::<()>().await;
                        }
                    };
                    let delivery = tokio::select! {
                        biased;
                        () = self.cancel.cancelled() => { delivery_cancel.cancel(); return WatchdogOutcome::Cancelled; },
                        () = self.clock.sleep(delivery_timeout) => { delivery_cancel.cancel(); false },
                        result = sender.send_follow_up(id, &self.policy.nudge_prompt, delivery_cancel.clone()) => result.is_ok(),
                        () = workspace => unreachable!("workspace monitor must not complete"),
                    };
                    let progressed = self.progress.snapshot().progressed_since(&before_send);
                    if delivery {
                        if progressed {
                            nudges = 0;
                            baseline = None;
                        } else {
                            nudges = nudges.saturating_add(1);
                            last_nudge = self.clock.now();
                            baseline = Some(before_send);
                        }
                    } else {
                        match decide_delivery_failure_action(self.policy, &state, progressed) {
                            StallAction::ResetNudges => {
                                nudges = 0;
                                baseline = None;
                            }
                            StallAction::Rerun => return WatchdogOutcome::Rerun,
                            StallAction::HandoverRestart => {
                                return WatchdogOutcome::HandoverRestart { nudges };
                            }
                            StallAction::FailStalled => return WatchdogOutcome::FailStalled,
                            _ => unreachable!("delivery failure policy returned an invalid action"),
                        }
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_clock::FakeClock;
    use noko_workflow::model::policy::resolve_stall_recovery;
    use std::task::Poll;

    #[tokio::test]
    async fn silent_attempt_without_follow_up_claims_rerun_at_threshold() {
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let progress = Arc::new(ProgressTracker::new(clock.clone()));
        let mut policy = resolve_stall_recovery(None, None, None, None);
        policy.enabled = true;
        policy.check_interval_seconds = 1;
        policy.stall_threshold_seconds = 1;
        let watchdog = Watchdog {
            policy: &policy,
            clock: clock.clone(),
            progress,
            follow_up: None,
            workspace_probe: None,
            cancel: CancellationToken::new(),
            handover_restarts: 0,
        };
        let run = watchdog.run();
        tokio::pin!(run);
        std::future::poll_fn(|cx| {
            assert!(run.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
        clock.advance(Duration::from_secs(1));
        assert_eq!(run.await, WatchdogOutcome::Rerun);
    }
    #[tokio::test]
    async fn cancellation_ends_wait_without_a_recovery_claim() {
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let mut policy = resolve_stall_recovery(None, None, None, None);
        policy.enabled = true;
        let cancel = CancellationToken::new();
        let watchdog = Watchdog {
            policy: &policy,
            progress: Arc::new(ProgressTracker::new(clock.clone())),
            clock,
            follow_up: None,
            workspace_probe: None,
            cancel: cancel.clone(),
            handover_restarts: 0,
        };
        cancel.cancel();
        assert_eq!(watchdog.run().await, WatchdogOutcome::Cancelled);
    }
    #[tokio::test]
    async fn follow_up_delivery_is_bounded_by_nudge_grace_not_check_interval() {
        use noko_session::{AdapterFuture, BackendSessionId};
        #[derive(Default)]
        struct Sender(std::sync::Mutex<Option<CancellationToken>>);
        impl FollowUpSender for Sender {
            fn send_follow_up<'a>(
                &'a self,
                _id: &'a BackendSessionId,
                _message: &'a str,
                cancel: CancellationToken,
            ) -> AdapterFuture<'a, ()> {
                *self.0.lock().unwrap() = Some(cancel);
                Box::pin(std::future::pending())
            }
        }
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let progress = Arc::new(ProgressTracker::new(clock.clone()));
        progress.observe_backend_event(true, Some(BackendSessionId::new("backend-1").unwrap()));
        let mut policy = resolve_stall_recovery(None, None, None, None);
        policy.enabled = true;
        policy.check_interval_seconds = 1;
        policy.stall_threshold_seconds = 1;
        policy.nudge_grace_seconds = 5;
        let sender = Sender::default();
        let watchdog = Watchdog {
            policy: &policy,
            clock: clock.clone(),
            progress,
            follow_up: Some(&sender),
            workspace_probe: None,
            cancel: CancellationToken::new(),
            handover_restarts: 0,
        };
        let run = watchdog.run();
        tokio::pin!(run);
        macro_rules! assert_pending {
            () => {
                std::future::poll_fn(|cx| {
                    assert!(run.as_mut().poll(cx).is_pending());
                    Poll::Ready(())
                })
                .await
            };
        }
        assert_pending!();
        clock.advance(Duration::from_secs(1));
        assert_pending!();
        let token = sender.0.lock().unwrap().clone().unwrap();
        // One check interval into the delivery, then just short of the grace deadline.
        for seconds in [1, 3] {
            clock.advance(Duration::from_secs(seconds));
            assert_pending!();
            assert!(!token.is_cancelled());
        }
        clock.advance(Duration::from_secs(1));
        assert_eq!(run.await, WatchdogOutcome::Rerun);
        assert!(token.is_cancelled());
    }
    #[tokio::test]
    async fn workspace_progress_during_failed_delivery_prevents_exhaustion() {
        use noko_session::{AdapterError, AdapterFuture, BackendSessionId};
        use std::sync::atomic::{AtomicUsize, Ordering};
        use tokio::sync::Notify;
        struct Probe(AtomicUsize);
        impl WorkspaceFingerprintProbe for Probe {
            fn fingerprint(
                &self,
            ) -> std::pin::Pin<
                Box<dyn std::future::Future<Output = Result<Option<String>, String>> + Send + '_>,
            > {
                let value = self.0.fetch_add(1, Ordering::SeqCst);
                Box::pin(async move { Ok(Some(if value == 0 { "old" } else { "new" }.into())) })
            }
        }
        struct Sender(Arc<Notify>);
        impl FollowUpSender for Sender {
            fn send_follow_up<'a>(
                &'a self,
                _id: &'a BackendSessionId,
                _message: &'a str,
                _cancel: CancellationToken,
            ) -> AdapterFuture<'a, ()> {
                Box::pin(async move {
                    self.0.notified().await;
                    Err(AdapterError("delivery failed".into()))
                })
            }
        }
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let progress = Arc::new(ProgressTracker::new(clock.clone()));
        let probe = Probe(AtomicUsize::new(0));
        // Establish a workspace baseline before the attempt becomes idle.
        progress
            .poll_workspace(&probe, Duration::from_secs(1))
            .await;
        progress.observe_backend_event(true, Some(BackendSessionId::new("backend-1").unwrap()));
        let mut policy = resolve_stall_recovery(None, None, None, None);
        policy.enabled = true;
        policy.check_interval_seconds = 1;
        policy.stall_threshold_seconds = 1;
        policy.max_handover_restarts = 0;
        let notified = Arc::new(Notify::new());
        let sender = Sender(notified.clone());
        let cancel = CancellationToken::new();
        // Tick-time probe should still see the old value; delivery-time probe sees the change.
        probe.0.store(0, Ordering::SeqCst);
        let watchdog = Watchdog {
            policy: &policy,
            clock: clock.clone(),
            progress: progress.clone(),
            follow_up: Some(&sender),
            workspace_probe: Some(&probe),
            cancel: cancel.clone(),
            handover_restarts: 0,
        };
        let run = watchdog.run();
        tokio::pin!(run);
        std::future::poll_fn(|cx| {
            assert!(run.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
        clock.advance(Duration::from_secs(1));
        std::future::poll_fn(|cx| {
            assert!(run.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
        assert_eq!(
            progress.snapshot().workspace_fingerprint.as_deref(),
            Some("new")
        );
        notified.notify_one();
        std::future::poll_fn(|cx| {
            assert!(run.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
        cancel.cancel();
        assert_eq!(run.await, WatchdogOutcome::Cancelled);
    }
}
