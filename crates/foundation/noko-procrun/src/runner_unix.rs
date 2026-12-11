use crate::{
    CommandSpec, ProcessReport, ProcrunError, RunResult, ShutdownProof, StreamKind,
    TerminationProfile, UnverifiedProcess, command::OutputCallback, lines::LineAssembler, proctree,
};
use rustix::process::{Pid, Signal};
use std::{
    os::{fd::AsRawFd, unix::process::ExitStatusExt},
    process::Stdio,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWriteExt},
    process::{Child, Command},
    sync::Notify,
};
use tokio_util::sync::CancellationToken;

// SAFETY: the pre-exec closure invokes only async-signal-safe system calls and uses
// storage allocated before fork. Each temporary descriptor is closed before exec.
#[allow(unsafe_code)]
fn configure_pre_exec(cmd: &mut Command, spec: &CommandSpec) -> Result<(), ProcrunError> {
    let sources: Vec<_> = spec.extra_files.iter().map(AsRawFd::as_raw_fd).collect();
    let minimum = i32::try_from(sources.len())
        .ok()
        .and_then(|n| n.checked_add(3))
        .ok_or_else(|| ProcrunError::InvalidCommand("too many extra files".into()))?;
    let mut staged = vec![-1; sources.len()];
    unsafe {
        cmd.pre_exec(move || {
            if libc::setpgid(0, 0) == -1 {
                return Err(std::io::Error::last_os_error());
            }
            for (i, fd) in sources.iter().enumerate() {
                staged[i] = libc::fcntl(*fd, libc::F_DUPFD_CLOEXEC, minimum);
                if staged[i] == -1 {
                    return Err(std::io::Error::last_os_error());
                }
            }
            for (i, fd) in staged.iter().enumerate() {
                let target = 3 + i as i32;
                if libc::dup2(*fd, target) == -1 || libc::fcntl(target, libc::F_SETFD, 0) == -1 {
                    return Err(std::io::Error::last_os_error());
                }
            }
            for fd in &staged {
                libc::close(*fd);
            }
            Ok(())
        });
    }
    Ok(())
}

pub(crate) fn spawn(spec: &CommandSpec) -> Result<Child, ProcrunError> {
    spec.validate()?;
    if spec.deadline.is_some_and(|d| d <= chrono::Utc::now()) {
        return Err(ProcrunError::Timeout);
    }
    let mut cmd = Command::new(&spec.path);
    cmd.args(&spec.args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if !spec.inherit_env {
        cmd.env_clear();
    }
    for key in &spec.unset_env {
        cmd.env_remove(key);
    }
    cmd.envs(spec.env.iter().map(|(k, v)| (k, v)));
    if let Some(dir) = &spec.dir {
        cmd.current_dir(dir);
    }
    configure_pre_exec(&mut cmd, spec)?;
    cmd.spawn().map_err(ProcrunError::Launch)
}

pub(crate) async fn stop_owner(owner: &UnverifiedProcess) -> Result<(), ProcrunError> {
    let mut child = owner.child.lock().await;
    let id = child
        .id()
        .filter(|id| Some(*id) == owner.process_group)
        .ok_or(ProcrunError::OwnershipLost)?;
    let pid = Pid::from_raw(id as i32).ok_or(ProcrunError::OwnershipLost)?;
    proctree::signal(pid, true, Signal::KILL);
    tokio::time::timeout(Duration::from_secs(2), child.wait())
        .await
        .map_err(|_| ProcrunError::Cleanup("process wait timed out".into()))?
        .map_err(ProcrunError::Io)?;
    proctree::barrier(pid).await
}

/// SIGKILLs a child's process group on drop unless disarmed, so that dropping the
/// run future, or returning early from it, cannot orphan the child's process tree.
///
/// A process group id stays reserved while its leader is unreaped or any member is
/// alive. The guard is therefore disarmed as soon as the group is confirmed gone,
/// or another handle has already reaped the leader.
struct ProcessGroupGuard {
    pgid: Pid,
    armed: bool,
}
impl ProcessGroupGuard {
    /// Returns `None` for ids that must never be signaled as a group.
    fn new(leader: u32) -> Option<Self> {
        let pgid = Pid::from_raw(i32::try_from(leader).ok()?)?;
        proctree::signalable(pgid).then(|| Self { pgid, armed: true })
    }
    fn disarm(&mut self) {
        self.armed = false;
    }
}
impl Drop for ProcessGroupGuard {
    fn drop(&mut self) {
        if self.armed {
            proctree::signal(self.pgid, true, Signal::KILL);
        }
    }
}

struct AbortTasks(Vec<tokio::task::AbortHandle>);
impl Drop for AbortTasks {
    fn drop(&mut self) {
        for task in &self.0 {
            task.abort();
        }
    }
}

struct DrainState {
    kind: StreamKind,
    cap: Option<u64>,
    total: Arc<AtomicU64>,
    limit: Option<u64>,
    notify: Arc<Notify>,
    chunk: Option<OutputCallback>,
    line: Option<OutputCallback>,
    retained: Arc<Mutex<Vec<u8>>>,
    capped: Arc<AtomicBool>,
}

async fn drain<R: AsyncRead + Unpin>(mut pipe: R, state: DrainState) -> Result<(), std::io::Error> {
    let DrainState {
        kind,
        cap,
        total,
        limit,
        notify,
        chunk,
        line,
        retained,
        capped,
    } = state;
    // A line never exceeds this stream's retention cap or the combined limit.
    let mut lines = LineAssembler::with_max(cap.or(limit).map_or(usize::MAX, |bound| {
        usize::try_from(bound).unwrap_or(usize::MAX)
    }));
    let mut buf = [0; 16384];
    loop {
        let n = pipe.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        let prev = total.fetch_add(n as u64, Ordering::Relaxed);
        let count = prev.saturating_add(n as u64);
        let within_limit = limit
            .map_or(n as u64, |l| l.saturating_sub(prev))
            .min(n as u64);
        // Callbacks never see bytes past the combined output limit.
        let allowed = &buf[..within_limit as usize];
        if !allowed.is_empty()
            && let Some(cb) = &chunk
        {
            cb(kind, allowed);
        }
        if limit.is_some_and(|l| count > l) {
            notify.notify_one();
        }
        if let Some(cb) = &line {
            lines.push(allowed, |data| cb(kind, data));
        }
        let mut out = retained.lock().unwrap_or_else(|e| e.into_inner());
        let keep = cap
            .unwrap_or(u64::MAX)
            .saturating_sub(out.len() as u64)
            .min(within_limit) as usize;
        if keep < n {
            capped.store(true, Ordering::Relaxed);
        }
        out.extend_from_slice(&buf[..keep]);
    }
    if let Some(cb) = &line {
        lines.finish(|data| cb(kind, data));
    }
    Ok(())
}

pub(crate) async fn run(
    spec: CommandSpec,
    cancel: CancellationToken,
) -> Result<RunResult, ProcrunError> {
    run_with_shutdown(spec, cancel).await.result
}

pub(crate) async fn run_with_shutdown(
    spec: CommandSpec,
    cancel: CancellationToken,
) -> ProcessReport {
    run_with_owner(spec, cancel, Arc::new(|_| {})).await
}

pub(crate) async fn run_with_owner(
    spec: CommandSpec,
    cancel: CancellationToken,
    observer: Arc<dyn Fn(UnverifiedProcess) + Send + Sync>,
) -> ProcessReport {
    let mut shutdown = ShutdownProof::NeverStarted;
    let mut child = None;
    let result = run_tracked(spec, cancel, &mut shutdown, &mut child, &observer).await;
    let owner = if shutdown == ShutdownProof::Unverified {
        child
    } else {
        None
    };
    ProcessReport {
        result,
        shutdown,
        owner,
    }
}

async fn run_tracked(
    mut spec: CommandSpec,
    cancel: CancellationToken,
    shutdown: &mut ShutdownProof,
    owner: &mut Option<UnverifiedProcess>,
    observer: &Arc<dyn Fn(UnverifiedProcess) + Send + Sync>,
) -> Result<RunResult, ProcrunError> {
    spec.validate()?;
    if cancel.is_cancelled() {
        return Err(ProcrunError::Cancelled);
    }
    let child = spawn(&spec)?;
    spec.extra_files.clear();
    let process_group = child.id();
    let shared = UnverifiedProcess {
        child: Arc::new(tokio::sync::Mutex::new(child)),
        process_group,
    };
    *owner = Some(shared.clone());
    *shutdown = ShutdownProof::Unverified;
    // Declared after `shared` so that it drops first, while the child is still held.
    let mut group = process_group
        .and_then(ProcessGroupGuard::new)
        .ok_or(ProcrunError::OwnershipLost)?;
    let pid = group.pgid;
    observer(shared.clone());
    let mut child = shared.child.lock().await;
    if child.id().is_none() {
        // Another handle already stopped and reaped the leader.
        group.disarm();
        return Err(ProcrunError::OwnershipLost);
    }
    let stdin = child.stdin.take();
    let input = spec.stdin.take();
    let stream = spec.stdin_stream.take();
    let writer = tokio::spawn(async move {
        if let Some(mut stdin) = stdin {
            if let Some(mut stream) = stream {
                let _ = tokio::io::copy(&mut stream, &mut stdin).await;
            } else if let Some(data) = input {
                for part in data.chunks(16384) {
                    if stdin.write_all(part).await.is_err() {
                        break;
                    }
                }
            }
        }
    });
    let mut cleanup_tasks = AbortTasks(vec![writer.abort_handle()]);
    let total = Arc::new(AtomicU64::new(0));
    let notify = Arc::new(Notify::new());
    let out_data = Arc::new(Mutex::new(Vec::new()));
    let err_data = Arc::new(Mutex::new(Vec::new()));
    let capped = Arc::new(AtomicBool::new(false));
    let mut stdout = tokio::spawn(drain(
        child.stdout.take().ok_or(ProcrunError::OwnershipLost)?,
        DrainState {
            kind: StreamKind::Stdout,
            cap: spec.stdout_limit,
            total: total.clone(),
            limit: spec.output_limit,
            notify: notify.clone(),
            chunk: spec.on_chunk.clone(),
            line: spec.on_line.clone(),
            retained: out_data.clone(),
            capped: capped.clone(),
        },
    ));
    cleanup_tasks.0.push(stdout.abort_handle());
    let mut stderr = tokio::spawn(drain(
        child.stderr.take().ok_or(ProcrunError::OwnershipLost)?,
        DrainState {
            kind: StreamKind::Stderr,
            cap: spec.stderr_limit,
            total: total.clone(),
            limit: spec.output_limit,
            notify: notify.clone(),
            chunk: spec.on_chunk.clone(),
            line: spec.on_line.clone(),
            retained: err_data.clone(),
            capped: capped.clone(),
        },
    ));
    cleanup_tasks.0.push(stderr.abort_handle());
    let deadline = spec
        .deadline
        .map(|d| (d - chrono::Utc::now()).to_std().unwrap_or_default());
    let timeout = async {
        match deadline {
            Some(d) => tokio::time::sleep(d).await,
            None => std::future::pending().await,
        }
    };
    tokio::pin!(timeout);
    let mut failure = None;
    let mut truncated = false;
    let cancellation_profile = if spec.termination == TerminationProfile::AwaitOwner {
        TerminationProfile::TerminateGroup
    } else {
        spec.termination
    };
    let status = tokio::select! {
        status = child.wait() => status.map_err(ProcrunError::Io)?,
        _ = cancel.cancelled() => { failure = Some(ProcrunError::Cancelled); proctree::terminate(&mut child, pid, cancellation_profile, Duration::from_millis(200)).await; child.wait().await.map_err(ProcrunError::Io)? },
        _ = &mut timeout => { failure = Some(ProcrunError::Timeout); proctree::terminate(&mut child, pid, cancellation_profile, Duration::from_millis(200)).await; child.wait().await.map_err(ProcrunError::Io)? },
        _ = notify.notified() => { truncated = true; proctree::terminate(&mut child, pid, spec.termination, Duration::from_millis(200)).await; child.wait().await.map_err(ProcrunError::Io)? },
    };
    if failure.is_some() || spec.termination != TerminationProfile::AwaitOwner {
        proctree::signal(pid, true, Signal::KILL);
        proctree::barrier(pid).await?;
        *shutdown = ShutdownProof::ConfirmedStopped;
    }
    // Either the group is confirmed gone, or `AwaitOwner` completed normally and
    // leaves any remaining members to the external owner.
    group.disarm();
    writer.abort();
    let deadline = tokio::time::Instant::now() + Duration::from_millis(500);
    match tokio::time::timeout_at(deadline, &mut stdout).await {
        Ok(Ok(Ok(()))) => (),
        Ok(Ok(Err(e))) => return Err(ProcrunError::Io(e)),
        _ => stdout.abort(),
    };
    match tokio::time::timeout_at(deadline, &mut stderr).await {
        Ok(Ok(Ok(()))) => (),
        Ok(Ok(Err(e))) => return Err(ProcrunError::Io(e)),
        _ => stderr.abort(),
    };
    let out = std::mem::take(&mut *out_data.lock().unwrap_or_else(|e| e.into_inner()));
    let err = std::mem::take(&mut *err_data.lock().unwrap_or_else(|e| e.into_inner()));
    truncated |= capped.load(Ordering::Relaxed);
    if let Some(error) = failure {
        return Err(error);
    }
    truncated |= spec
        .output_limit
        .is_some_and(|l| total.load(Ordering::Relaxed) > l);
    Ok(RunResult {
        stdout_retained_bytes: out.len() as u64,
        stdout_invalid_utf8: std::str::from_utf8(&out).is_err(),
        stdout: out,
        stderr: err,
        exit_code: status
            .code()
            .unwrap_or_else(|| 128 + status.signal().unwrap_or(0)),
        signaled: status.signal().is_some(),
        truncated,
        survivors: 0,
    })
}

#[cfg(test)]
mod tests {
    use super::ProcessGroupGuard;

    #[test]
    fn guard_refuses_ids_that_would_signal_broadly() {
        for id in [0, 1, u32::MAX] {
            // Disarm anything wrongly constructed before it can be dropped.
            let accepted = ProcessGroupGuard::new(id).map(|mut guard| guard.disarm());
            assert!(accepted.is_none(), "{id}");
        }
    }
}
