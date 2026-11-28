//! Deadline-bounded polling through an injected GET operation.
use noko_clock::{Clock, InstantUtc};
use std::{future::Future, time::Duration};

#[derive(Debug, PartialEq, Eq)]
pub enum PollError<E> {
    DeadlineExceeded,
    InvalidInterval,
    Get(E),
}

/// Fetch an operation using GET until the callback returns a completed value.
/// An incomplete operation is represented by `Ok(None)`.
pub async fn poll_operation<T, E, F, Fut>(
    clock: &dyn Clock,
    deadline: InstantUtc,
    interval: Duration,
    mut get: F,
) -> Result<T, PollError<E>>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<Option<T>, E>>,
{
    if interval.is_zero() {
        return Err(PollError::InvalidInterval);
    }
    loop {
        if clock.now() >= deadline {
            return Err(PollError::DeadlineExceeded);
        }
        if let Some(value) = get().await.map_err(PollError::Get)? {
            if clock.now() >= deadline {
                return Err(PollError::DeadlineExceeded);
            }
            return Ok(value);
        }
        let now = clock.now();
        if now >= deadline {
            return Err(PollError::DeadlineExceeded);
        }
        let remaining = (deadline - now)
            .to_std()
            .map_err(|_| PollError::DeadlineExceeded)?;
        clock.sleep(interval.min(remaining)).await;
        if clock.now() >= deadline {
            return Err(PollError::DeadlineExceeded);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_clock::FakeClock;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    #[tokio::test]
    async fn deadline_after_sleep_prevents_another_get() {
        let start = chrono::Utc::now();
        let clock = Arc::new(FakeClock::new(start));
        let gets = Arc::new(AtomicUsize::new(0));
        let work_clock = clock.clone();
        let work_gets = gets.clone();
        let task = tokio::spawn(async move {
            poll_operation(
                &*work_clock,
                start + chrono::TimeDelta::seconds(2),
                Duration::from_secs(10),
                || {
                    work_gets.fetch_add(1, Ordering::SeqCst);
                    async { Ok::<_, ()>(None::<()>) }
                },
            )
            .await
        });
        while clock.pending_waiters() == 0 {
            tokio::task::yield_now().await;
        }
        assert_eq!(gets.load(Ordering::SeqCst), 1);
        clock.advance(Duration::from_secs(2));
        assert_eq!(task.await.unwrap(), Err(PollError::DeadlineExceeded));
        assert_eq!(gets.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn expired_deadline_never_invokes_get() {
        let start = chrono::Utc::now();
        let clock = FakeClock::new(start);
        let mut gets = 0;
        let result = poll_operation(&clock, start, Duration::from_secs(1), || {
            gets += 1;
            async { Ok::<_, ()>(Some(())) }
        })
        .await;
        assert_eq!(result, Err(PollError::DeadlineExceeded));
        assert_eq!(gets, 0);
    }
}
