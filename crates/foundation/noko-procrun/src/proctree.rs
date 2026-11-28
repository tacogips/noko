use crate::{ProcrunError, TerminationProfile};
use rustix::process::{Pid, Signal, kill_process, kill_process_group, test_kill_process_group};
use std::time::Duration;

pub(crate) fn signal(pid: Pid, group: bool, sig: Signal) {
    let _ = if group {
        kill_process_group(pid, sig)
    } else {
        kill_process(pid, sig)
    };
}

pub(crate) async fn terminate(pid: Pid, profile: TerminationProfile, grace: Duration) {
    let group = profile != TerminationProfile::AwaitOwner;
    if profile != TerminationProfile::KillGroupAlways {
        signal(pid, group, Signal::TERM);
        tokio::time::sleep(grace).await;
    }
    signal(pid, group, Signal::KILL);
}

pub(crate) async fn barrier(pid: Pid) -> Result<(), ProcrunError> {
    let end = tokio::time::Instant::now() + Duration::from_secs(2);
    loop {
        match test_kill_process_group(pid) {
            Err(rustix::io::Errno::SRCH) => return Ok(()),
            Err(e) => return Err(ProcrunError::Cleanup(e.to_string())),
            Ok(()) if tokio::time::Instant::now() >= end => {
                return Err(ProcrunError::Cleanup(
                    "process group survived cleanup".into(),
                ));
            }
            Ok(()) => tokio::time::sleep(Duration::from_millis(10)).await,
        }
    }
}
