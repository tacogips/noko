//! Monitored execution boundary and legacy adapter bridges.

pub mod agent;
pub mod driver;
pub mod placed;
pub mod plugin;
pub mod projection;
pub mod sleep;
pub mod stdio;

use std::sync::Arc;

use noko_clock::InstantUtc;
use noko_session::{
    AdapterFuture, BackendSessionId, NodeAdapter, NodeOutcome, NodePayload, SessionEnvelope,
    StdioNodeExecutor, StepEnvelope,
};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use crate::stall::{handover::HandoverEnvironment, progress::ProgressTracker};

/// Event observed directly from an executing backend.
#[derive(Debug, Clone, PartialEq)]
pub struct ObservedBackendEvent {
    pub kind: String,
    pub is_heartbeat: bool,
    pub backend_session_id: Option<BackendSessionId>,
    pub streamed_text_delta: Option<String>,
    pub payload: Value,
    pub observed_at: InstantUtc,
}

/// Receives events before the attempt completes.
pub trait AttemptEventSink: Send + Sync {
    /// Publish ingress before returning a future for receipt and forwarding.
    fn on_event(&self, event: ObservedBackendEvent) -> AdapterFuture<'_, ()>;
}

/// Durable receipt boundary for backend events.
pub trait BackendEventReceipt: Send + Sync {
    fn persist<'a>(&'a self, event: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()>;

    /// Persist an event associated with a specific attempt.
    fn persist_attempt<'a>(
        &'a self,
        _session: &'a noko_session::SessionId,
        _execution: &'a noko_session::ExecutionId,
        event: &'a ObservedBackendEvent,
    ) -> AdapterFuture<'a, ()> {
        self.persist(event)
    }
}

/// Binds a receipt to the identity of one execution attempt.
pub struct AttemptBoundReceipt {
    inner: Arc<dyn BackendEventReceipt>,
    session: noko_session::SessionId,
    execution: noko_session::ExecutionId,
}

impl AttemptBoundReceipt {
    pub fn new(
        inner: Arc<dyn BackendEventReceipt>,
        session: noko_session::SessionId,
        execution: noko_session::ExecutionId,
    ) -> Self {
        Self {
            inner,
            session,
            execution,
        }
    }
}

impl BackendEventReceipt for AttemptBoundReceipt {
    fn persist<'a>(&'a self, event: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        self.inner
            .persist_attempt(&self.session, &self.execution, event)
    }
}

/// Observer called only after receipt persistence succeeds.
pub trait BackendEventObserver: Send + Sync {
    fn forward<'a>(&'a self, event: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()>;
}

/// Makes live ingress visible before receipt persistence and observer forwarding.
pub struct ReceiptedAttemptEventSink {
    pub progress: Arc<ProgressTracker>,
    pub receipt: Arc<dyn BackendEventReceipt>,
    pub observer: Option<Arc<dyn BackendEventObserver>>,
}

impl ReceiptedAttemptEventSink {
    /// Synchronous liveness publication which precedes all other event work.
    pub(crate) fn publish_ingress(&self, event: &ObservedBackendEvent) {
        self.progress
            .observe_backend_event(event.is_heartbeat, event.backend_session_id.clone());
    }

    /// Receipt persistence followed by observer forwarding.
    pub(crate) fn deliver(&self, event: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        Box::pin(async move {
            self.receipt.persist(&event).await?;
            if let Some(observer) = &self.observer {
                observer.forward(&event).await?;
            }
            Ok(())
        })
    }
}

impl AttemptEventSink for ReceiptedAttemptEventSink {
    fn on_event(&self, event: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        self.publish_ingress(&event);
        self.deliver(event)
    }
}

/// Attempt-scoped identity, cancellation, and live event boundary.
#[derive(Clone)]
pub struct AttemptExecutionContext {
    pub session_envelope: SessionEnvelope,
    pub step_envelope: StepEnvelope,
    pub cancel: CancellationToken,
    /// Maximum time allowed for interrupted backend cleanup.
    pub teardown_timeout: std::time::Duration,
    pub events: Arc<dyn AttemptEventSink>,
}

/// Proves that work owned by a legacy backend has stopped.
pub trait LegacyTeardownHook: Send + Sync {
    fn stop_and_wait<'a>(&'a self, ctx: &'a AttemptExecutionContext) -> AdapterFuture<'a, ()>;
}

/// Teardown contract used before retrying or replacing a stopped attempt.
#[derive(Clone, Default)]
pub enum LegacyTeardownPolicy {
    /// Legacy work cannot be proven stopped and replacement must fail closed.
    #[default]
    Unverified,
    /// An explicit hook must succeed and the wrapper must also be joined.
    VerifiedBy(Arc<dyn LegacyTeardownHook>),
    /// Native monitored work observes cancellation and resolves only once stopped.
    Monitored,
    /// Monitored work joins cooperatively and then supplies explicit shutdown proof.
    MonitoredVerifiedBy(Arc<dyn LegacyTeardownHook>),
}

/// Runner-owned agent execution contract.
pub trait MonitoredNodeAdapter: Send + Sync {
    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome>;
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        LegacyTeardownPolicy::Monitored
    }
    /// Redaction and workspace context used when a stalled attempt is handed over.
    fn handover_environment(&self) -> HandoverEnvironment {
        HandoverEnvironment::default()
    }
}

/// Runner-owned standard I/O execution contract.
pub trait MonitoredStdioExecutor: Send + Sync {
    fn execute_stdio_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome>;
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        LegacyTeardownPolicy::Monitored
    }
}

/// Compatibility bridge; dropping its future does not prove external teardown.
pub struct LegacyNodeAdapter {
    pub inner: Arc<dyn NodeAdapter>,
    teardown: LegacyTeardownPolicy,
}

impl LegacyNodeAdapter {
    #[must_use]
    pub fn new(inner: Arc<dyn NodeAdapter>) -> Self {
        Self {
            inner,
            teardown: LegacyTeardownPolicy::Unverified,
        }
    }

    /// Require this hook to prove teardown before allowing a replacement.
    #[must_use]
    pub fn with_teardown_hook(mut self, hook: Arc<dyn LegacyTeardownHook>) -> Self {
        self.teardown = LegacyTeardownPolicy::VerifiedBy(hook);
        self
    }
}

impl MonitoredNodeAdapter for LegacyNodeAdapter {
    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        _ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.inner.execute(payload)
    }
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        self.teardown.clone()
    }
}

/// Compatibility bridge for legacy standard I/O executors.
pub struct LegacyStdioExecutor {
    pub inner: Arc<dyn StdioNodeExecutor>,
    teardown: LegacyTeardownPolicy,
}

impl LegacyStdioExecutor {
    #[must_use]
    pub fn new(inner: Arc<dyn StdioNodeExecutor>) -> Self {
        Self {
            inner,
            teardown: LegacyTeardownPolicy::Unverified,
        }
    }

    /// Require this hook to prove teardown before allowing a replacement.
    #[must_use]
    pub fn with_teardown_hook(mut self, hook: Arc<dyn LegacyTeardownHook>) -> Self {
        self.teardown = LegacyTeardownPolicy::VerifiedBy(hook);
        self
    }
}

impl MonitoredStdioExecutor for LegacyStdioExecutor {
    fn execute_stdio_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        _ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.inner.execute_stdio(payload)
    }
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        self.teardown.clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_clock::{Clock, FakeClock};
    use std::sync::atomic::{AtomicBool, Ordering};
    use tokio::sync::Notify;

    struct Receipt {
        entered: Arc<Notify>,
        release: Arc<Notify>,
    }
    impl BackendEventReceipt for Receipt {
        fn persist<'a>(&'a self, _event: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
            Box::pin(async move {
                self.entered.notify_one();
                self.release.notified().await;
                Ok(())
            })
        }
    }
    struct Observer(AtomicBool);
    impl BackendEventObserver for Observer {
        fn forward<'a>(&'a self, _event: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
            Box::pin(async move {
                self.0.store(true, Ordering::SeqCst);
                Ok(())
            })
        }
    }
    #[tokio::test]
    async fn ingress_precedes_receipt_and_receipt_precedes_forwarding() {
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let progress = Arc::new(ProgressTracker::new(clock.clone()));
        let entered = Arc::new(Notify::new());
        let release = Arc::new(Notify::new());
        let observer = Arc::new(Observer(AtomicBool::new(false)));
        let sink = ReceiptedAttemptEventSink {
            progress: progress.clone(),
            receipt: Arc::new(Receipt {
                entered: entered.clone(),
                release: release.clone(),
            }),
            observer: Some(observer.clone()),
        };
        let baseline = progress.snapshot().baseline();
        let delivery = sink.on_event(ObservedBackendEvent {
            kind: "message".into(),
            is_heartbeat: false,
            backend_session_id: Some(BackendSessionId::new("backend-1").unwrap()),
            streamed_text_delta: None,
            payload: Value::Null,
            observed_at: clock.now(),
        });
        assert!(progress.snapshot().progressed_since(&baseline));
        assert!(!observer.0.load(Ordering::SeqCst));
        tokio::pin!(delivery);
        std::future::poll_fn(|cx| {
            assert!(delivery.as_mut().poll(cx).is_pending());
            std::task::Poll::Ready(())
        })
        .await;
        entered.notified().await;
        assert!(!observer.0.load(Ordering::SeqCst));
        release.notify_one();
        delivery.await.unwrap();
        assert!(observer.0.load(Ordering::SeqCst));
    }
}
