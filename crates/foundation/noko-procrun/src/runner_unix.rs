use crate::{
    CommandSpec, ProcrunError, RunResult, StreamKind, TerminationProfile, command::OutputCallback,
    proctree,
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
    let mut pending = Vec::new();
    let mut buf = [0; 16384];
    loop {
        let n = pipe.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        if let Some(cb) = &chunk {
            cb(kind, &buf[..n]);
        }
        let prev = total.fetch_add(n as u64, Ordering::Relaxed);
        let count = prev.saturating_add(n as u64);
        let within_limit = limit
            .map_or(n as u64, |l| l.saturating_sub(prev))
            .min(n as u64);
        if limit.is_some_and(|l| count > l) {
            notify.notify_one();
        }
        if let Some(cb) = &line {
            for b in &buf[..within_limit as usize] {
                pending.push(*b);
                if *b == b'\n' {
                    cb(kind, &pending);
                    pending.clear();
                }
            }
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
    if !pending.is_empty()
        && let Some(cb) = &line
    {
        cb(kind, &pending);
    }
    Ok(())
}

pub(crate) async fn run(
    spec: CommandSpec,
    cancel: CancellationToken,
) -> Result<RunResult, ProcrunError> {
    spec.validate()?;
    if cancel.is_cancelled() {
        return Err(ProcrunError::Cancelled);
    }
    let mut child = spawn(&spec)?;
    let pid = Pid::from_raw(child.id().ok_or(ProcrunError::OwnershipLost)? as i32)
        .ok_or(ProcrunError::OwnershipLost)?;
    let stdin = child.stdin.take();
    let input = spec.stdin.clone();
    let writer = tokio::spawn(async move {
        if let (Some(mut stdin), Some(data)) = (stdin, input) {
            for part in data.chunks(16384) {
                if stdin.write_all(part).await.is_err() {
                    break;
                }
            }
        }
    });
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
        _ = cancel.cancelled() => { failure = Some(ProcrunError::Cancelled); proctree::terminate(pid, cancellation_profile, Duration::from_millis(200)).await; child.wait().await.map_err(ProcrunError::Io)? },
        _ = &mut timeout => { failure = Some(ProcrunError::Timeout); proctree::terminate(pid, cancellation_profile, Duration::from_millis(200)).await; child.wait().await.map_err(ProcrunError::Io)? },
        _ = notify.notified() => { truncated = true; proctree::terminate(pid, spec.termination, Duration::from_millis(200)).await; child.wait().await.map_err(ProcrunError::Io)? },
    };
    if failure.is_some() || spec.termination != TerminationProfile::AwaitOwner {
        proctree::signal(pid, true, Signal::KILL);
        proctree::barrier(pid).await?;
    }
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
