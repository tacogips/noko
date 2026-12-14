use noko_clock::Clock;
use std::{process::ExitStatus, time::Duration};

#[cfg(unix)]
const POLL_STEP: Duration = Duration::from_millis(20);

/// Maps Unix signal termination to the conventional 128 + signal status.
pub fn exit_code(status: ExitStatus) -> i32 {
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        status
            .code()
            .unwrap_or_else(|| 128 + status.signal().unwrap_or(0))
    }
    #[cfg(not(unix))]
    {
        status.code().unwrap_or(1)
    }
}

/// Terminates the entire process group, escalating after the grace period.
///
/// The grace is bounded by measured monotonic time, so slow sleeps under load
/// cannot stretch it. A nominal countdown of the same length is a second bound
/// that ends the loop even for a clock whose monotonic time never advances.
#[cfg(unix)]
pub async fn terminate_process_group(pgid: u32, grace: Duration, clock: &dyn Clock) {
    use rustix::process::{Pid, Signal, kill_process_group, test_kill_process_group};
    let Some(pid) = i32::try_from(pgid).ok().and_then(Pid::from_raw) else {
        return;
    };
    let _ = kill_process_group(pid, Signal::TERM);
    let start = clock.monotonic_now();
    let mut nominal = grace;
    loop {
        let elapsed = clock.monotonic_now().saturating_duration_since(start);
        let left = grace.saturating_sub(elapsed).min(nominal);
        if left.is_zero() {
            break;
        }
        if test_kill_process_group(pid).is_err() {
            return;
        }
        let step = left.min(POLL_STEP);
        clock.sleep(step).await;
        nominal = nominal.saturating_sub(step);
    }
    let _ = kill_process_group(pid, Signal::KILL);
}
#[cfg(not(unix))]
pub async fn terminate_process_group(_pgid: u32, _grace: Duration, _clock: &dyn Clock) {}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use noko_clock::{InstantUtc, MonotonicInstant, SystemClock};
    use std::{
        future::Future,
        os::unix::process::CommandExt,
        pin::Pin,
        process::{Command, Stdio},
        sync::Mutex,
    };

    /// A clock whose sleeps take `SLOWDOWN` times longer in monotonic time than
    /// requested, without really sleeping.
    struct SlowClock {
        base: MonotonicInstant,
        state: Mutex<(Duration, usize)>,
    }
    const SLOWDOWN: u32 = 10;
    impl Clock for SlowClock {
        fn now(&self) -> InstantUtc {
            SystemClock.now()
        }
        fn monotonic_now(&self) -> MonotonicInstant {
            let offset = self.state.lock().map_or(Duration::ZERO, |state| state.0);
            self.base.checked_add(offset).unwrap_or(self.base)
        }
        fn sleep(&self, duration: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
            if let Ok(mut state) = self.state.lock() {
                state.0 = state.0.saturating_add(duration * SLOWDOWN);
                state.1 += 1;
            }
            Box::pin(std::future::ready(()))
        }
        fn sleep_until(&self, _: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
            Box::pin(std::future::ready(()))
        }
    }

    #[tokio::test]
    async fn grace_is_bounded_by_measured_time_not_sleep_count() {
        let dir = tempfile::tempdir().unwrap();
        let ready = dir.path().join("ready");
        let mut child = Command::new("/bin/sh")
            .arg("-c")
            // `exec` keeps the group to one process, which `child.wait()` reaps,
            // so no orphan lingers as a zombie; the ignored TERM survives exec.
            .arg("trap '' TERM; : > \"$1\"; exec sleep 30")
            .arg("sh")
            .arg(&ready)
            .process_group(0)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let pgid = child.id();
        tokio::time::timeout(Duration::from_secs(20), async {
            while !ready.exists() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("child must install its TERM trap");

        let clock = SlowClock {
            base: SystemClock.monotonic_now(),
            state: Mutex::new((Duration::ZERO, 0)),
        };
        terminate_process_group(pgid, Duration::from_secs(2), &clock).await;
        let sleeps = clock.state.lock().unwrap().1;
        // 2 s of measured grace at 10 x 20 ms per sleep is 10 sleeps; a nominal
        // countdown would take 100.
        assert!((8..=10).contains(&sleeps), "sleeps: {sleeps}");

        let status = child.wait().unwrap();
        assert!(!status.success());
        let pid = rustix::process::Pid::from_raw(i32::try_from(pgid).unwrap()).unwrap();
        tokio::time::timeout(Duration::from_secs(30), async {
            while rustix::process::test_kill_process_group(pid).is_ok() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("process group must be dead");
    }
}
