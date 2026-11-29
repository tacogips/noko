//! Attempt progress visible before event receipt persistence.

use std::{
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex, MutexGuard},
    time::Duration,
};

use noko_clock::{Clock, InstantUtc};
use noko_session::BackendSessionId;

/// Nonblocking workspace observation, implemented by the runner's host.
pub trait WorkspaceFingerprintProbe: Send + Sync {
    /// Obtain a fingerprint; failure leaves the previous observation unchanged.
    fn fingerprint(
        &self,
    ) -> Pin<Box<dyn Future<Output = Result<Option<String>, String>> + Send + '_>>;
}

/// Point-in-time progress used by watchdog decisions.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProgressSnapshot {
    pub last_backend_event_seq: u64,
    pub last_backend_event_at: InstantUtc,
    pub last_progress_at: InstantUtc,
    pub observed_backend_session_id: Option<BackendSessionId>,
    pub workspace_fingerprint: Option<String>,
}

/// Baseline captured immediately before follow-up delivery.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProgressBaseline {
    sequence: u64,
    fingerprint: Option<String>,
}

impl ProgressSnapshot {
    /// Preserve this baseline regardless of the delivery result.
    #[must_use]
    pub fn baseline(&self) -> ProgressBaseline {
        ProgressBaseline {
            sequence: self.last_backend_event_seq,
            fingerprint: self.workspace_fingerprint.clone(),
        }
    }

    /// Detect backend or workspace progress since a pre-send snapshot.
    #[must_use]
    pub fn progressed_since(&self, baseline: &ProgressBaseline) -> bool {
        self.last_backend_event_seq > baseline.sequence
            || self.workspace_fingerprint != baseline.fingerprint
    }
}

/// Tracks live ingress independently of durable receipts and observers.
pub struct ProgressTracker {
    clock: Arc<dyn Clock>,
    state: Mutex<ProgressSnapshot>,
}

impl ProgressTracker {
    #[must_use]
    pub fn new(clock: Arc<dyn Clock>) -> Self {
        let now = clock.now();
        Self {
            clock,
            state: Mutex::new(ProgressSnapshot {
                last_backend_event_seq: 0,
                last_backend_event_at: now,
                last_progress_at: now,
                observed_backend_session_id: None,
                workspace_fingerprint: None,
            }),
        }
    }

    fn state(&self) -> MutexGuard<'_, ProgressSnapshot> {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Publish ingress synchronously before any receipt or observer awaits.
    pub fn observe_backend_event(
        &self,
        is_heartbeat: bool,
        backend_session_id: Option<BackendSessionId>,
    ) {
        let mut state = self.state();
        if let Some(id) = backend_session_id {
            state.observed_backend_session_id = Some(id);
        }
        if !is_heartbeat {
            state.last_backend_event_seq = state.last_backend_event_seq.saturating_add(1);
            state.last_backend_event_at = state.last_backend_event_at.max(self.clock.now());
            state.last_progress_at = state.last_progress_at.max(state.last_backend_event_at);
        }
    }

    #[must_use]
    pub fn snapshot(&self) -> ProgressSnapshot {
        self.state().clone()
    }

    /// Poll without holding the tracker lock; timeout never leaves a spawned task.
    pub async fn poll_workspace(&self, probe: &dyn WorkspaceFingerprintProbe, timeout: Duration) {
        let fingerprint = tokio::select! {
            result = probe.fingerprint() => result.ok().flatten(),
            () = self.clock.sleep(timeout) => None,
        };
        if let Some(fingerprint) = fingerprint {
            let mut state = self.state();
            if state.workspace_fingerprint.as_ref() != Some(&fingerprint) {
                state.workspace_fingerprint = Some(fingerprint);
                state.last_progress_at = state.last_progress_at.max(self.clock.now());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_clock::FakeClock;

    #[test]
    fn heartbeat_binds_backend_without_progress_and_live_event_advances() {
        let start = chrono::Utc::now();
        let clock = Arc::new(FakeClock::new(start));
        let tracker = ProgressTracker::new(clock.clone());
        let baseline = tracker.snapshot().baseline();
        clock.advance(Duration::from_secs(1));
        tracker.observe_backend_event(true, Some(BackendSessionId::new("backend-1").unwrap()));
        let snapshot = tracker.snapshot();
        assert_eq!(
            snapshot.observed_backend_session_id.unwrap().as_str(),
            "backend-1"
        );
        assert_eq!(snapshot.last_backend_event_at, start);
        assert!(!tracker.snapshot().progressed_since(&baseline));
        tracker.observe_backend_event(false, None);
        assert!(tracker.snapshot().progressed_since(&baseline));
        assert_eq!(tracker.snapshot().last_backend_event_at, clock.now());
    }

    struct Probe(&'static str);
    impl WorkspaceFingerprintProbe for Probe {
        fn fingerprint(
            &self,
        ) -> Pin<Box<dyn Future<Output = Result<Option<String>, String>> + Send + '_>> {
            Box::pin(async move { Ok(Some(self.0.to_owned())) })
        }
    }

    #[tokio::test]
    async fn workspace_change_is_visible_against_pre_send_baseline() {
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let tracker = ProgressTracker::new(clock.clone());
        tracker
            .poll_workspace(&Probe("one"), Duration::from_secs(2))
            .await;
        let baseline = tracker.snapshot().baseline();
        clock.advance(Duration::from_secs(1));
        tracker
            .poll_workspace(&Probe("two"), Duration::from_secs(2))
            .await;
        let snapshot = tracker.snapshot();
        assert!(snapshot.progressed_since(&baseline));
        assert_eq!(snapshot.last_progress_at, clock.now());
    }

    struct PendingProbe;
    impl WorkspaceFingerprintProbe for PendingProbe {
        fn fingerprint(
            &self,
        ) -> Pin<Box<dyn Future<Output = Result<Option<String>, String>> + Send + '_>> {
            Box::pin(std::future::pending())
        }
    }

    #[tokio::test]
    async fn pending_probe_times_out_without_modifying_progress() {
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let tracker = ProgressTracker::new(clock.clone());
        let before = tracker.snapshot();
        let poll = tracker.poll_workspace(&PendingProbe, Duration::from_secs(1));
        tokio::pin!(poll);
        std::future::poll_fn(|cx| {
            assert!(poll.as_mut().poll(cx).is_pending());
            std::task::Poll::Ready(())
        })
        .await;
        clock.advance(Duration::from_secs(1));
        poll.await;
        assert_eq!(tracker.snapshot(), before);
    }
}
