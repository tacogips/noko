//! Injected-clock sleep dispatch.

use noko_clock::{Clock, InstantUtc};
use tokio_util::sync::CancellationToken;

/// Whether a sleep completed or the parent run was cancelled.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SleepOutcome {
    Completed,
    Cancelled,
}

/// Sleep until the deadline while preserving parent cancellation precedence.
pub async fn execute_sleep(
    clock: &dyn Clock,
    deadline: InstantUtc,
    cancel: &CancellationToken,
) -> SleepOutcome {
    tokio::select! {
        biased;
        () = cancel.cancelled() => SleepOutcome::Cancelled,
        () = clock.sleep_until(deadline) => {
            if cancel.is_cancelled() { SleepOutcome::Cancelled } else { SleepOutcome::Completed }
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_clock::FakeClock;
    #[tokio::test]
    async fn cancelled_token_wins_over_expired_deadline() {
        let clock = FakeClock::new(chrono::Utc::now());
        let cancel = CancellationToken::new();
        cancel.cancel();
        assert_eq!(
            execute_sleep(&clock, clock.now(), &cancel).await,
            SleepOutcome::Cancelled
        );
    }
}
