use crate::{Clock, InstantUtc, MonotonicInstant};
use std::{future::Future, pin::Pin, time::Duration};

/// The real UTC wall clock.
#[derive(Debug, Default, Clone, Copy)]
pub struct SystemClock;

impl Clock for SystemClock {
    fn now(&self) -> InstantUtc {
        chrono::Utc::now()
    }
    fn monotonic_now(&self) -> MonotonicInstant {
        MonotonicInstant::system_now()
    }
    fn sleep(&self, duration: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(tokio::time::sleep(duration))
    }
    fn sleep_until(&self, deadline: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(async move {
            // Read the wall clock when first polled, not when the future is made.
            let duration = (deadline - self.now()).to_std().unwrap_or(Duration::ZERO);
            tokio::time::sleep(duration).await;
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sleep_until_creates_no_tokio_timer_at_call_time() {
        // Creating a Tokio sleep outside a runtime panics, so this fails if the
        // timer is created at call time. It does not detect a duration computed
        // at call time; `sleep_until_computes_the_duration_when_polled` does.
        let deadline = SystemClock.now() - chrono::TimeDelta::seconds(1);
        let future = SystemClock.sleep_until(deadline);
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap()
            .block_on(future);
    }

    #[test]
    fn sleep_until_computes_the_duration_when_polled() {
        // The deadline passes between making the future and polling it, so the
        // duration must be zero. One computed at call time would still be about
        // 50ms, and paused Tokio time would then reach the 10ms timeout first.
        let deadline = SystemClock.now() + chrono::TimeDelta::milliseconds(50);
        let future = SystemClock.sleep_until(deadline);
        std::thread::sleep(Duration::from_millis(80));
        let outcome = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .start_paused(true)
            .build()
            .unwrap()
            .block_on(async { tokio::time::timeout(Duration::from_millis(10), future).await });
        assert!(outcome.is_ok(), "slept for a stale duration: {outcome:?}");
    }

    #[tokio::test]
    async fn monotonic_now_advances_across_a_sleep() {
        let before = SystemClock.monotonic_now();
        SystemClock.sleep(Duration::from_millis(5)).await;
        let elapsed = SystemClock
            .monotonic_now()
            .saturating_duration_since(before);
        assert!(elapsed >= Duration::from_millis(5));
    }
}
