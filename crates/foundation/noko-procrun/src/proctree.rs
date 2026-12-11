use crate::{ProcrunError, TerminationProfile};
use rustix::io::Errno;
use rustix::process::{Pid, Signal, kill_process, kill_process_group, test_kill_process_group};
use std::time::Duration;
use tokio::{
    process::Child,
    time::{Instant, sleep, sleep_until, timeout_at},
};

/// `kill(-1)` signals every process the caller may signal, so ids up to 1 are
/// never targets.
pub(crate) fn signalable(pid: Pid) -> bool {
    pid.as_raw_nonzero().get() > 1
}

pub(crate) fn signal(pid: Pid, group: bool, sig: Signal) {
    if !signalable(pid) {
        return;
    }
    let _ = if group {
        kill_process_group(pid, sig)
    } else {
        kill_process(pid, sig)
    };
}

/// Stop the child (and its group, unless the profile is `AwaitOwner`), allowing
/// `grace` after SIGTERM. Returns early only once nothing signaled remains.
/// `child` may or may not be reaped on return; the caller still waits on it.
pub(crate) async fn terminate(
    child: &mut Child,
    pid: Pid,
    profile: TerminationProfile,
    grace: Duration,
) {
    let group = profile != TerminationProfile::AwaitOwner;
    if profile != TerminationProfile::KillGroupAlways {
        signal(pid, group, Signal::TERM);
        if stopped_within(child, group.then_some(pid), grace).await {
            return;
        }
    }
    signal(pid, group, Signal::KILL);
}

/// Whether the child, and every member of `group` if given, stopped in `grace`.
async fn stopped_within(child: &mut Child, group: Option<Pid>, grace: Duration) -> bool {
    let end = Instant::now() + grace;
    match timeout_at(end, child.wait()).await {
        Err(_) => return false,
        Ok(Err(_)) => {
            sleep_until(end).await;
            return false;
        }
        Ok(Ok(_)) => {}
    }
    // The leader exiting does not mean its descendants have.
    let Some(group) = group else {
        return true;
    };
    loop {
        if test_kill_process_group(group) == Err(Errno::SRCH) {
            return true;
        }
        if Instant::now() >= end {
            return false;
        }
        sleep(Duration::from_millis(10)).await;
    }
}

pub(crate) async fn barrier(pid: Pid) -> Result<(), ProcrunError> {
    wait_for_absence(|| test_kill_process_group(pid), Duration::from_secs(2)).await
}

async fn wait_for_absence(
    mut probe: impl FnMut() -> Result<(), Errno>,
    grace: Duration,
) -> Result<(), ProcrunError> {
    let end = tokio::time::Instant::now() + grace;
    loop {
        match probe() {
            Err(Errno::SRCH) => return Ok(()),
            // XNU can report EPERM while an existing group has only exiting
            // members. Keep waiting for ESRCH within the same cleanup deadline.
            Err(Errno::PERM) if cfg!(target_os = "macos") && tokio::time::Instant::now() < end => {}
            Err(e) => return Err(ProcrunError::Cleanup(e.to_string())),
            Ok(()) if tokio::time::Instant::now() >= end => {
                return Err(ProcrunError::Cleanup(
                    "process group survived cleanup".into(),
                ));
            }
            Ok(()) => (),
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

#[cfg(test)]
mod terminate_tests;

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    #[tokio::test]
    async fn transient_group_permission_error_waits_for_confirmed_absence() {
        let mut answers = [Err(Errno::PERM), Ok(()), Err(Errno::SRCH)].into_iter();
        assert!(
            wait_for_absence(|| answers.next().unwrap(), Duration::from_secs(2))
                .await
                .is_ok()
        );
        assert!(answers.next().is_none());
    }

    #[tokio::test]
    async fn persistent_group_permission_error_remains_unverified() {
        let result = wait_for_absence(|| Err(Errno::PERM), Duration::from_millis(30)).await;
        assert!(
            matches!(result, Err(ProcrunError::Cleanup(error)) if error == Errno::PERM.to_string())
        );
    }
}
