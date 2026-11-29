use noko_clock::Clock;
use std::{process::ExitStatus, time::Duration};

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
#[cfg(unix)]
pub async fn terminate_process_group(pgid: u32, grace: Duration, clock: &dyn Clock) {
    use rustix::process::{Pid, Signal, kill_process_group, test_kill_process_group};
    let Some(pid) = i32::try_from(pgid).ok().and_then(Pid::from_raw) else {
        return;
    };
    let _ = kill_process_group(pid, Signal::TERM);
    let mut remaining = grace;
    while !remaining.is_zero() {
        if test_kill_process_group(pid).is_err() {
            return;
        }
        let step = remaining.min(Duration::from_millis(20));
        clock.sleep(step).await;
        remaining = remaining.saturating_sub(step);
    }
    let _ = kill_process_group(pid, Signal::KILL);
}
#[cfg(not(unix))]
pub async fn terminate_process_group(_pgid: u32, _grace: Duration, _clock: &dyn Clock) {}
