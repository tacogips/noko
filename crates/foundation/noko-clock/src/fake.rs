use crate::{Clock, InstantUtc, MonotonicInstant};
use std::{
    collections::BTreeMap,
    future::Future,
    pin::Pin,
    sync::{Mutex, MutexGuard},
    time::Duration,
};
use tokio::sync::oneshot;

type Key = (InstantUtc, u64);

/// Cap on the simulated monotonic offset (about a century), which keeps
/// `origin + offset` representable.
const MAX_MONOTONIC_OFFSET: Duration = Duration::from_secs(100 * 365 * 24 * 60 * 60);

#[derive(Debug)]
struct State {
    now: InstantUtc,
    monotonic_offset: Duration,
    next_id: u64,
    waiters: BTreeMap<Key, oneshot::Sender<()>>,
}

/// A manually advanced clock for deterministic tests.
#[derive(Debug)]
pub struct FakeClock {
    monotonic_origin: tokio::time::Instant,
    state: Mutex<State>,
}

impl FakeClock {
    /// Creates a clock at the given instant.
    #[must_use]
    pub fn new(start: InstantUtc) -> Self {
        Self {
            monotonic_origin: tokio::time::Instant::now(),
            state: Mutex::new(State {
                now: start,
                monotonic_offset: Duration::ZERO,
                next_id: 0,
                waiters: BTreeMap::new(),
            }),
        }
    }
    fn state(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }
    /// Moves wall and monotonic time forward, waking all due sleepers.
    pub fn advance(&self, delta: Duration) {
        let due = {
            let mut state = self.state();
            state.monotonic_offset = state
                .monotonic_offset
                .saturating_add(delta)
                .min(MAX_MONOTONIC_OFFSET);
            let delta = chrono::TimeDelta::from_std(delta).unwrap_or(chrono::TimeDelta::MAX);
            state.now = state
                .now
                .checked_add_signed(delta)
                .unwrap_or(InstantUtc::MAX_UTC);
            take_due(&mut state)
        };
        for waiter in due {
            let _ = waiter.send(());
        }
    }
    /// Sets the wall clock and wakes all sleepers due at the new instant.
    ///
    /// This models a wall-clock adjustment: monotonic time does not change.
    pub fn set(&self, instant: InstantUtc) {
        let due = {
            let mut state = self.state();
            state.now = instant;
            take_due(&mut state)
        };
        for waiter in due {
            let _ = waiter.send(());
        }
    }
    /// Returns the number of registered sleepers.
    #[must_use]
    pub fn pending_waiters(&self) -> usize {
        self.state().waiters.len()
    }
}

fn take_due(state: &mut State) -> Vec<oneshot::Sender<()>> {
    let mut due = Vec::new();
    while state
        .waiters
        .first_key_value()
        .is_some_and(|(key, _)| key.0 <= state.now)
    {
        if let Some((_, waiter)) = state.waiters.pop_first() {
            due.push(waiter);
        }
    }
    due
}

struct Registration<'a> {
    clock: &'a FakeClock,
    key: Key,
}
impl Drop for Registration<'_> {
    fn drop(&mut self) {
        self.clock.state().waiters.remove(&self.key);
    }
}

impl Clock for FakeClock {
    fn now(&self) -> InstantUtc {
        self.state().now
    }
    fn monotonic_now(&self) -> MonotonicInstant {
        let offset = self.state().monotonic_offset;
        let origin = MonotonicInstant::new(self.monotonic_origin);
        origin.checked_add(offset).unwrap_or(origin)
    }
    fn sleep(&self, duration: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        let delta = chrono::TimeDelta::from_std(duration).unwrap_or(chrono::TimeDelta::MAX);
        let deadline = self
            .now()
            .checked_add_signed(delta)
            .unwrap_or(InstantUtc::MAX_UTC);
        self.sleep_until(deadline)
    }
    fn sleep_until(&self, deadline: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(async move {
            let (receiver, registration) = {
                let mut state = self.state();
                if deadline <= state.now {
                    return;
                }
                let id = state.next_id;
                state.next_id = state
                    .next_id
                    .checked_add(1)
                    .expect("fake clock waiter ID exhausted");
                let key = (deadline, id);
                let (sender, receiver) = oneshot::channel();
                state.waiters.insert(key, sender);
                (receiver, Registration { clock: self, key })
            };
            let _registration = registration;
            let _ = receiver.await;
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        sync::{Arc, Mutex},
        task::{Context, Poll, Wake, Waker},
    };

    struct RecordWake {
        id: u8,
        order: Arc<Mutex<Vec<u8>>>,
    }
    impl Wake for RecordWake {
        fn wake(self: Arc<Self>) {
            self.wake_by_ref();
        }
        fn wake_by_ref(self: &Arc<Self>) {
            self.order.lock().unwrap().push(self.id);
        }
    }
    #[tokio::test]
    async fn immediate_and_cancelled_sleepers() {
        let start = chrono::Utc::now();
        let clock = FakeClock::new(start);
        clock.sleep(Duration::ZERO).await;
        clock
            .sleep_until(start - chrono::TimeDelta::seconds(1))
            .await;
        assert_eq!(clock.pending_waiters(), 0);
        let mut future = clock.sleep(Duration::from_secs(5));
        std::future::poll_fn(|cx| {
            assert!(future.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
        assert_eq!(clock.pending_waiters(), 1);
        drop(future);
        assert_eq!(clock.pending_waiters(), 0);
        clock.advance(Duration::from_secs(5));
        SystemClock
            .sleep_until(start - chrono::TimeDelta::seconds(1))
            .await;
    }
    use crate::SystemClock;
    #[test]
    fn wakes_in_deadline_then_registration_order() {
        let start = chrono::Utc::now();
        let clock = FakeClock::new(start);
        let order = Arc::new(Mutex::new(Vec::new()));
        let mut sleepers: Vec<_> = [10, 5, 5, 15]
            .into_iter()
            .map(|seconds| clock.sleep(Duration::from_secs(seconds)))
            .collect();
        for (id, future) in sleepers.iter_mut().enumerate() {
            let waker = Waker::from(Arc::new(RecordWake {
                id: id as u8,
                order: Arc::clone(&order),
            }));
            assert!(
                future
                    .as_mut()
                    .poll(&mut Context::from_waker(&waker))
                    .is_pending()
            );
        }
        clock.advance(Duration::from_secs(15));
        assert_eq!(*order.lock().unwrap(), [1, 2, 0, 3]);
        assert_eq!(clock.pending_waiters(), 0);
    }
    #[test]
    fn incremental_advance_only_wakes_due_sleepers() {
        let start = chrono::Utc::now();
        let clock = FakeClock::new(start);
        let order = Arc::new(Mutex::new(Vec::new()));
        let mut sleepers: Vec<_> = [10, 5, 5, 15]
            .into_iter()
            .map(|seconds| clock.sleep(Duration::from_secs(seconds)))
            .collect();
        let wakers: Vec<_> = (0..4)
            .map(|id| {
                Waker::from(Arc::new(RecordWake {
                    id,
                    order: Arc::clone(&order),
                }))
            })
            .collect();
        for (future, waker) in sleepers.iter_mut().zip(&wakers) {
            assert!(
                future
                    .as_mut()
                    .poll(&mut Context::from_waker(waker))
                    .is_pending()
            );
        }
        assert_eq!(clock.pending_waiters(), 4);

        clock.advance(Duration::from_secs(5));
        assert_eq!(clock.now(), start + chrono::TimeDelta::seconds(5));
        assert_eq!(*order.lock().unwrap(), [1, 2]);
        for id in [1, 2] {
            assert_eq!(
                sleepers[id]
                    .as_mut()
                    .poll(&mut Context::from_waker(&wakers[id])),
                Poll::Ready(())
            );
        }
        for id in [0, 3] {
            assert!(
                sleepers[id]
                    .as_mut()
                    .poll(&mut Context::from_waker(&wakers[id]))
                    .is_pending()
            );
        }
        assert_eq!(clock.pending_waiters(), 2);

        clock.advance(Duration::from_secs(5));
        assert_eq!(clock.now(), start + chrono::TimeDelta::seconds(10));
        assert_eq!(*order.lock().unwrap(), [1, 2, 0]);
        assert_eq!(
            sleepers[0]
                .as_mut()
                .poll(&mut Context::from_waker(&wakers[0])),
            Poll::Ready(())
        );
        assert!(
            sleepers[3]
                .as_mut()
                .poll(&mut Context::from_waker(&wakers[3]))
                .is_pending()
        );
        assert_eq!(clock.pending_waiters(), 1);

        clock.advance(Duration::from_secs(5));
        assert_eq!(clock.now(), start + chrono::TimeDelta::seconds(15));
        assert_eq!(*order.lock().unwrap(), [1, 2, 0, 3]);
        assert_eq!(
            sleepers[3]
                .as_mut()
                .poll(&mut Context::from_waker(&wakers[3])),
            Poll::Ready(())
        );
        assert_eq!(clock.pending_waiters(), 0);
    }

    #[test]
    fn monotonic_time_follows_advance_and_ignores_wall_adjustments() {
        let start = chrono::Utc::now();
        let clock = FakeClock::new(start);
        let origin = clock.monotonic_now();
        assert_eq!(clock.monotonic_now(), origin);
        clock.advance(Duration::from_secs(7));
        let advanced = clock.monotonic_now();
        assert_eq!(
            advanced.saturating_duration_since(origin),
            Duration::from_secs(7)
        );
        clock.set(start - chrono::TimeDelta::days(1));
        assert_eq!(clock.monotonic_now(), advanced);
        clock.set(start + chrono::TimeDelta::days(1));
        assert_eq!(clock.monotonic_now(), advanced);
        assert_eq!(origin.saturating_duration_since(advanced), Duration::ZERO);
        clock.advance(Duration::MAX);
        assert_eq!(
            clock.monotonic_now().saturating_duration_since(origin),
            MAX_MONOTONIC_OFFSET
        );
    }

    #[test]
    fn set_updates_time_and_only_wakes_due_sleepers() {
        let start = chrono::Utc::now();
        let clock = FakeClock::new(start);
        let order = Arc::new(Mutex::new(Vec::new()));
        let mut sleepers: Vec<_> = [5, 15]
            .into_iter()
            .map(|seconds| clock.sleep(Duration::from_secs(seconds)))
            .collect();
        let wakers: Vec<_> = (0..2)
            .map(|id| {
                Waker::from(Arc::new(RecordWake {
                    id,
                    order: Arc::clone(&order),
                }))
            })
            .collect();
        for (future, waker) in sleepers.iter_mut().zip(&wakers) {
            assert!(
                future
                    .as_mut()
                    .poll(&mut Context::from_waker(waker))
                    .is_pending()
            );
        }
        assert_eq!(clock.pending_waiters(), 2);
        clock.set(start + chrono::TimeDelta::seconds(10));
        assert_eq!(clock.now(), start + chrono::TimeDelta::seconds(10));
        assert_eq!(*order.lock().unwrap(), [0]);
        assert_eq!(
            sleepers[0]
                .as_mut()
                .poll(&mut Context::from_waker(&wakers[0])),
            Poll::Ready(())
        );
        assert!(
            sleepers[1]
                .as_mut()
                .poll(&mut Context::from_waker(&wakers[1]))
                .is_pending()
        );
        assert_eq!(clock.pending_waiters(), 1);
        clock.set(start + chrono::TimeDelta::seconds(15));
        assert_eq!(clock.now(), start + chrono::TimeDelta::seconds(15));
        assert_eq!(*order.lock().unwrap(), [0, 1]);
        assert_eq!(
            sleepers[1]
                .as_mut()
                .poll(&mut Context::from_waker(&wakers[1])),
            Poll::Ready(())
        );
        assert_eq!(clock.pending_waiters(), 0);
    }
}
