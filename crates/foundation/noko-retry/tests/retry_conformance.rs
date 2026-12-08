use chrono::Utc;
use noko_clock::FakeClock;
use noko_retry::{
    Jitter, MAX_DURATION_MS, RetryError, RetryPolicy, StopReason, Verdict, apply_jitter_ms, execute,
};
use proptest::prelude::*;
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

fn policy() -> RetryPolicy {
    RetryPolicy {
        max_attempts: 3,
        base_delay: Duration::from_millis(100),
        max_delay: None,
        max_elapsed: None,
        max_exponent: 0,
        jitter: Jitter::None,
    }
}
fn verdict(retryable: bool) -> Verdict {
    Verdict {
        retryable,
        retry_after: None,
    }
}

#[test]
fn decisions_and_boundaries() {
    let mut p = policy();
    assert_eq!(
        p.next(0, false, &verdict(false), Duration::ZERO).1,
        StopReason::NonRetryable
    );
    assert_eq!(
        p.next(0, false, &verdict(true), Duration::ZERO).1,
        StopReason::MethodNotRetryable
    );
    p.max_elapsed = Some(Duration::from_millis(100));
    assert_eq!(
        p.next(
            0,
            true,
            &Verdict {
                retryable: true,
                retry_after: Some(Duration::from_millis(20))
            },
            Duration::from_millis(90)
        ),
        (Duration::ZERO, StopReason::RetryExhausted)
    );
    p.max_delay = Some(Duration::ZERO);
    assert_eq!(p.backoff(0), Duration::ZERO);
    assert_eq!(p.retry_after_delay_ms(100), 0);
    p.max_delay = None;
    p.base_delay = Duration::from_secs(1_000_000);
    assert_eq!(p.backoff_ms(u32::MAX), MAX_DURATION_MS);
    // A limit beyond the formal duration cap is compared without being clamped.
    p.max_elapsed = Some(Duration::from_millis(MAX_DURATION_MS + 100));
    p.base_delay = Duration::from_millis(100);
    assert_eq!(
        p.next(
            0,
            true,
            &verdict(true),
            Duration::from_millis(MAX_DURATION_MS)
        )
        .1,
        StopReason::Succeeded
    );
}

#[test]
fn jitter_vectors() {
    let mut p = policy();
    p.jitter = Jitter::Deterministic {
        fraction_bps: 5_000,
    };
    assert_eq!(
        (0..3).map(|i| p.backoff_ms(i)).collect::<Vec<_>>(),
        [125, 300, 400]
    );
    assert_eq!(
        (0..3)
            .map(|i| apply_jitter_ms(100, i, &p.jitter))
            .collect::<Vec<_>>(),
        [125, 150, 100]
    );
    p.jitter = Jitter::Uniform {
        lo_bps: 5_000,
        hi_bps: 15_000,
        sample: Arc::new(|| 0.5),
    };
    assert_eq!(p.backoff_ms(0), 100);
}

#[tokio::test]
async fn cancellation_and_precedence() {
    let clock = FakeClock::new(Utc::now());
    let token = CancellationToken::new();
    token.cancel();
    let (result, stats) = execute(
        &clock,
        token,
        &policy(),
        true,
        |_| verdict(true),
        |_| async { Err::<(), _>("failed") },
    )
    .await;
    assert_eq!(result, Err(RetryError::NotStarted));
    assert_eq!(stats.request_attempts, 0);
    assert_eq!(stats.stop_reason, StopReason::NotStarted);
    for retryable in [false, true] {
        let (_, stats) = execute(
            &clock,
            CancellationToken::new(),
            &policy(),
            false,
            |_| verdict(retryable),
            |_| async { Err::<(), _>("failed") },
        )
        .await;
        assert_eq!(stats.request_attempts, 1);
        assert_eq!(
            stats.stop_reason,
            if retryable {
                StopReason::MethodNotRetryable
            } else {
                StopReason::NonRetryable
            }
        );
    }
    let token = CancellationToken::new();
    let p = policy();
    let future = execute(
        &clock,
        token.clone(),
        &p,
        true,
        |_| verdict(true),
        |_| async { Err::<(), _>("failed") },
    );
    tokio::pin!(future);
    tokio::select! { biased; result = &mut future => panic!("unexpected completion: {result:?}"), _ = tokio::task::yield_now() => {} }
    token.cancel();
    let (_, stats) = future.await;
    assert_eq!(stats.stop_reason, StopReason::Canceled);
    assert_eq!(stats.backoff_total, Duration::ZERO);
}

#[tokio::test]
async fn fake_clock_completed_sleep_is_accounted() {
    let clock = FakeClock::new(Utc::now());
    let p = policy();
    let future = execute(
        &clock,
        CancellationToken::new(),
        &p,
        true,
        |_| verdict(true),
        |i| async move { if i == 0 { Err("failed") } else { Ok(42) } },
    );
    tokio::pin!(future);
    tokio::select! { biased; result = &mut future => panic!("unexpected completion: {result:?}"), _ = tokio::task::yield_now() => {} }
    clock.advance(Duration::from_millis(100));
    let (result, stats) = future.await;
    assert_eq!(result, Ok(42));
    assert_eq!(stats.request_attempts, 2);
    assert_eq!(stats.retry_attempts, 1);
    assert_eq!(stats.backoff_total, Duration::from_millis(100));
}

proptest! {
    #[test]
    fn delays_respect_bounds(base in any::<u64>(), cap in any::<u64>(), attempt in any::<u32>(), ra in any::<u64>(), fraction in any::<u32>()) {
        let mut p = policy();
        p.base_delay = Duration::from_millis(base);
        p.max_delay = Some(Duration::from_millis(cap));
        p.jitter = Jitter::Deterministic { fraction_bps: fraction };
        prop_assert!(p.backoff_ms(attempt) <= MAX_DURATION_MS);
        prop_assert!(p.backoff_ms(attempt) <= cap);
        prop_assert!(p.retry_after_delay_ms(ra) <= cap);
    }
    #[test]
    fn attempt_bounds(max in 0u32..12) {
        let mut p = policy(); p.max_attempts = max; p.base_delay = Duration::ZERO;
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let clock = FakeClock::new(Utc::now());
        let (_, stats) = rt.block_on(execute(&clock, CancellationToken::new(), &p, true, |_| verdict(true), |_| async { Err::<(), _>(()) }));
        prop_assert!(stats.request_attempts <= max.max(1));
        prop_assert!(stats.request_attempts == 0 || stats.retry_attempts < stats.request_attempts);
    }
}

#[tokio::test]
async fn cancellation_before_sleep_does_not_count_backoff() {
    let clock = FakeClock::new(Utc::now());
    let token = CancellationToken::new();
    let operation_token = token.clone();
    let (_, stats) = execute(
        &clock,
        token,
        &policy(),
        true,
        |_| verdict(true),
        move |_| {
            let token = operation_token.clone();
            async move {
                token.cancel();
                Err::<(), _>("failed")
            }
        },
    )
    .await;
    assert_eq!(stats.stop_reason, StopReason::Canceled);
    assert_eq!(stats.request_attempts, 1);
    assert_eq!(stats.retry_attempts, 0);
    assert_eq!(stats.backoff_total, Duration::ZERO);
}

#[test]
fn uniform_jitter_clamps_samples_and_policy_caps() {
    let mut p = policy();
    for (sample, expected) in [
        (-1.0, 50),
        (0.0, 50),
        (1.0, 150),
        (2.0, 150),
        (f64::NAN, 50),
    ] {
        p.jitter = Jitter::Uniform {
            lo_bps: 5_000,
            hi_bps: 15_000,
            sample: Arc::new(move || sample),
        };
        assert_eq!(p.backoff_ms(0), expected);
    }
    p.max_delay = Some(Duration::from_millis(120));
    assert_eq!(p.backoff_ms(0), 50);
    p.jitter = Jitter::Uniform {
        lo_bps: 5_000,
        hi_bps: 15_000,
        sample: Arc::new(|| 1.0),
    };
    assert_eq!(p.backoff_ms(0), 120);
}

#[test]
fn backoff_never_overshoots_max_elapsed() {
    let mut p = policy();
    p.max_attempts = 10;
    p.max_elapsed = Some(Duration::from_millis(250));
    let at = |p: &RetryPolicy, attempt, elapsed| p.next_ms(attempt, true, &verdict(true), elapsed);
    // Ending exactly on the limit is allowed; one millisecond past it is not.
    assert_eq!(at(&p, 0, 150), (100, StopReason::Succeeded));
    assert_eq!(at(&p, 0, 151), (0, StopReason::RetryExhausted));
    assert_eq!(at(&p, 1, 50), (200, StopReason::Succeeded));
    assert_eq!(at(&p, 2, 0), (0, StopReason::RetryExhausted));
    assert_eq!(
        p.next(1, true, &verdict(true), Duration::from_millis(51)),
        (Duration::ZERO, StopReason::RetryExhausted)
    );
    // A zero limit still means unlimited.
    p.max_elapsed = Some(Duration::ZERO);
    assert_eq!(at(&p, 2, 1_000), (400, StopReason::Succeeded));
}

#[tokio::test]
async fn execution_stops_instead_of_sleeping_past_max_elapsed() {
    let clock = FakeClock::new(Utc::now());
    let mut p = policy();
    p.max_attempts = 5;
    p.max_elapsed = Some(Duration::from_millis(150));
    let future = execute(
        &clock,
        CancellationToken::new(),
        &p,
        true,
        |_| verdict(true),
        |_| async { Err::<(), _>("failed") },
    );
    tokio::pin!(future);
    tokio::select! { biased; result = &mut future => panic!("unexpected completion: {result:?}"), _ = tokio::task::yield_now() => {} }
    clock.advance(Duration::from_millis(100));
    // The next 200 ms backoff would end at 300 ms, so no further sleep may start.
    let (result, stats) = tokio::time::timeout(Duration::from_secs(5), future)
        .await
        .expect("must not sleep past max_elapsed");
    assert_eq!(result, Err(RetryError::Operation("failed")));
    assert_eq!(stats.stop_reason, StopReason::RetryExhausted);
    assert_eq!(stats.request_attempts, 2);
    assert_eq!(stats.backoff_total, Duration::from_millis(100));
}
