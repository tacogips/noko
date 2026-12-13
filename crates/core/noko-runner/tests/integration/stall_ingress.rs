//! Regression coverage for progress ingress while durable forwarding is delayed.

use noko_clock::{Clock, FakeClock};
use noko_runner::{
    dispatch::{
        AttemptEventSink, BackendEventObserver, BackendEventReceipt, ObservedBackendEvent,
        ReceiptedAttemptEventSink,
    },
    stall::{
        progress::ProgressTracker,
        watchdog::{Watchdog, WatchdogOutcome},
    },
};
use noko_session::{AdapterError, AdapterFuture, BackendSessionId, FollowUpSender};
use noko_workflow::model::policy::resolve_stall_recovery;
use std::{
    future::Future,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    task::Poll,
    time::Duration,
};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

struct Receipt(Arc<Notify>);
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            self.0.notified().await;
            Ok(())
        })
    }
}
struct Observer {
    entered: AtomicBool,
    release: Arc<Notify>,
}
impl BackendEventObserver for Observer {
    fn forward<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            self.entered.store(true, Ordering::SeqCst);
            self.release.notified().await;
            Ok(())
        })
    }
}
struct Sender {
    entered: AtomicBool,
    release: Arc<Notify>,
}
impl FollowUpSender for Sender {
    fn send_follow_up<'a>(
        &'a self,
        id: &'a BackendSessionId,
        _: &'a str,
        _: CancellationToken,
    ) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            assert_eq!(id.as_str(), "backend-1");
            self.entered.store(true, Ordering::SeqCst);
            self.release.notified().await;
            Err(AdapterError("delivery failed".into()))
        })
    }
}
async fn assert_pending<F: Future>(mut future: std::pin::Pin<&mut F>) {
    std::future::poll_fn(|cx| {
        assert!(future.as_mut().poll(cx).is_pending());
        Poll::Ready(())
    })
    .await;
}
async fn progress_during_delivery(timeout: bool) {
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let progress = Arc::new(ProgressTracker::new(clock.clone()));
    progress.observe_backend_event(true, Some(BackendSessionId::new("backend-1").unwrap()));
    let mut policy = resolve_stall_recovery(None, None, None, None);
    policy.enabled = true;
    policy.check_interval_seconds = 1;
    policy.stall_threshold_seconds = 1;
    policy.nudge_grace_seconds = 1;
    policy.max_handover_restarts = 0;
    let sender = Sender {
        entered: AtomicBool::new(false),
        release: Arc::new(Notify::new()),
    };
    let cancel = CancellationToken::new();
    let watchdog = Watchdog {
        policy: &policy,
        clock: clock.clone(),
        progress: progress.clone(),
        follow_up: Some(&sender),
        workspace_probe: None,
        cancel: cancel.clone(),
        handover_restarts: 0,
    };
    let run = watchdog.run();
    tokio::pin!(run);
    assert_pending(run.as_mut()).await;
    clock.advance(Duration::from_secs(1));
    assert_pending(run.as_mut()).await;
    assert!(sender.entered.load(Ordering::SeqCst));
    let receipt_release = Arc::new(Notify::new());
    let observer = Arc::new(Observer {
        entered: AtomicBool::new(false),
        release: Arc::new(Notify::new()),
    });
    let sink = ReceiptedAttemptEventSink {
        progress,
        receipt: Arc::new(Receipt(receipt_release.clone())),
        observer: Some(observer.clone()),
    };
    let event = sink.on_event(ObservedBackendEvent {
        kind: "message".into(),
        is_heartbeat: false,
        backend_session_id: None,
        streamed_text_delta: None,
        payload: serde_json::Value::Null,
        observed_at: clock.now(),
    });
    tokio::pin!(event);
    assert_pending(event.as_mut()).await;
    assert!(!observer.entered.load(Ordering::SeqCst));
    if timeout {
        clock.advance(Duration::from_secs(1));
    } else {
        sender.release.notify_one();
    }
    assert_pending(run.as_mut()).await;
    assert!(!observer.entered.load(Ordering::SeqCst));
    receipt_release.notify_one();
    assert_pending(event.as_mut()).await;
    assert!(observer.entered.load(Ordering::SeqCst));
    observer.release.notify_one();
    event.await.unwrap();
    cancel.cancel();
    assert_eq!(run.await, WatchdogOutcome::Cancelled);
}
#[tokio::test]
async fn ingress_prevents_false_exhaustion_on_failed_delivery_while_receipt_is_pending() {
    progress_during_delivery(false).await;
}
#[tokio::test]
async fn ingress_prevents_false_exhaustion_on_delivery_timeout_while_receipt_is_pending() {
    progress_during_delivery(true).await;
}
