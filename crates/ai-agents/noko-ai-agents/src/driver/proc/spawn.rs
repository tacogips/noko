use super::{
    BoundedLineFramer, ExitOutcome, ProcessError, ProcessRequest, READ_CHUNK_BYTES, StderrTail,
    StreamName, exit_code, terminate_process_group,
};
use crate::core::{AgentError, ChildEnvironment, EnvMap};
use noko_clock::Clock;
use noko_redact::Redactor;
use std::{collections::VecDeque, future::Future, path::Path, pin::Pin, process::Stdio, sync::Arc};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    process::{Child, Command},
};
use tokio_util::sync::CancellationToken;

type LineCallbackFuture = Pin<Box<dyn Future<Output = Result<(), AgentError>> + Send>>;

pub(crate) struct ProcessGroupGuard {
    child: Child,
    pgid: Option<u32>,
    armed: bool,
}
impl ProcessGroupGuard {
    pub(crate) fn new(child: Child, pgid: Option<u32>) -> Self {
        Self {
            child,
            pgid,
            armed: true,
        }
    }
    pub(crate) fn pgid(&self) -> Option<u32> {
        self.pgid
    }
    pub(crate) fn child_mut(&mut self) -> &mut Child {
        &mut self.child
    }
    pub(crate) fn disarm(&mut self) {
        self.armed = false;
    }
}
impl std::ops::Deref for ProcessGroupGuard {
    type Target = Child;
    fn deref(&self) -> &Child {
        &self.child
    }
}
impl std::ops::DerefMut for ProcessGroupGuard {
    fn deref_mut(&mut self) -> &mut Child {
        &mut self.child
    }
}
impl Drop for ProcessGroupGuard {
    fn drop(&mut self) {
        if self.armed {
            #[cfg(unix)]
            if let Some(pid) = self
                .pgid
                .and_then(|id| i32::try_from(id).ok())
                .and_then(rustix::process::Pid::from_raw)
            {
                let _ = rustix::process::kill_process_group(pid, rustix::process::Signal::KILL);
            }
            let _ = self.child.start_kill();
        }
    }
}

pub fn spawn_piped_group(
    executable: &str,
    args: &[String],
    cwd: Option<&Path>,
    env: &EnvMap,
    extra_env: &ChildEnvironment,
) -> Result<(Child, Option<u32>), ProcessError> {
    let mut cmd = Command::new(executable);
    cmd.args(args)
        .env_clear()
        .envs(env)
        .envs(extra_env.iter_exposed())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    if let Some(cwd) = cwd {
        cmd.current_dir(cwd);
    }
    #[cfg(unix)]
    cmd.process_group(0);
    let child = cmd
        .spawn()
        .map_err(|e| ProcessError::Spawn(e.to_string()))?;
    let pgid = child.id();
    Ok((child, pgid))
}

pub async fn run_streaming_lines<F>(
    req: ProcessRequest,
    cancel: CancellationToken,
    clock: Arc<dyn Clock>,
    redactor: &Redactor,
    mut on_stdout_line: F,
) -> Result<ExitOutcome, ProcessError>
where
    F: FnMut(Vec<u8>) -> Pin<Box<dyn Future<Output = Result<(), AgentError>> + Send>> + Send,
{
    if cancel.is_cancelled() {
        return Err(ProcessError::Cancelled);
    }
    let (child, pgid) = spawn_piped_group(
        &req.executable,
        &req.args,
        req.cwd.as_deref(),
        &req.env,
        &req.extra_env,
    )?;
    let mut child = ProcessGroupGuard::new(child, pgid);
    let mut stdout = child
        .stdout
        .take()
        .ok_or_else(|| ProcessError::Io("missing stdout".into()))?;
    let mut stderr = child
        .stderr
        .take()
        .ok_or_else(|| ProcessError::Io("missing stderr".into()))?;
    let mut stdin = child.stdin.take();
    let input = req.stdin.unwrap_or_default();
    let writer = async move {
        if let Some(mut pipe) = stdin.take() {
            for chunk in input.chunks(READ_CHUNK_BYTES) {
                if let Err(err) = pipe.write_all(chunk).await {
                    if err.kind() == std::io::ErrorKind::BrokenPipe {
                        return Ok(());
                    }
                    return Err(ProcessError::Io(err.to_string()));
                }
            }
            if let Err(err) = pipe.shutdown().await
                && err.kind() != std::io::ErrorKind::BrokenPipe
            {
                return Err(ProcessError::Io(err.to_string()));
            }
        }
        Ok::<(), ProcessError>(())
    };
    tokio::pin!(writer);
    let mut writing = true;
    let mut out_open = true;
    let mut err_open = true;
    let mut out_frame = BoundedLineFramer::new(req.max_stdout_line_bytes);
    let mut err_frame = BoundedLineFramer::new(req.max_stderr_line_bytes);
    let mut out_buf = vec![0; READ_CHUNK_BYTES];
    let mut err_buf = vec![0; READ_CHUNK_BYTES];
    let mut tail = StderrTail::new();
    let mut queued = VecDeque::new();
    let mut callback: Option<LineCallbackFuture> = None;
    let result: Result<_, ProcessError> = async {
        while out_open || err_open || writing || callback.is_some() || !queued.is_empty() {
            if cancel.is_cancelled() {
                return Err(ProcessError::Cancelled);
            }
            if callback.is_none() && let Some(line) = queued.pop_front() {
                callback = Some(on_stdout_line(line));
            }
            tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(ProcessError::Cancelled),
                result = &mut writer, if writing => { result?; writing = false; },
                result = async { callback.as_mut().expect("guarded callback").await }, if callback.is_some() => {
                    result.map_err(|e| ProcessError::Io(e.to_string()))?;
                    callback = None;
                },
                result = stdout.read(&mut out_buf), if out_open && callback.is_none() && queued.is_empty() => {
                    let n = result.map_err(|e| ProcessError::Io(e.to_string()))?;
                    if n == 0 { out_open = false; if let Some(line) = out_frame.finish().map_err(|limit| ProcessError::OutputLimitExceeded { stream: StreamName::Stdout, limit })? { queued.push_back(line); } }
                    else { queued.extend(out_frame.push_chunk(&out_buf[..n]).map_err(|limit| ProcessError::OutputLimitExceeded { stream: StreamName::Stdout, limit })?); }
                },
                result = stderr.read(&mut err_buf), if err_open => {
                    let n = result.map_err(|e| ProcessError::Io(e.to_string()))?;
                    if n == 0 { err_open = false; if let Some(line) = err_frame.finish().map_err(|limit| ProcessError::OutputLimitExceeded { stream: StreamName::Stderr, limit })? { tail.push(&line, redactor); } }
                    else { for mut line in err_frame.push_chunk(&err_buf[..n]).map_err(|limit| ProcessError::OutputLimitExceeded { stream: StreamName::Stderr, limit })? { line.push(b'\n'); tail.push(&line, redactor); } }
                }
            }
        }
        let status = tokio::select! { biased; _ = cancel.cancelled() => return Err(ProcessError::Cancelled), result = child.wait() => result.map_err(|e| ProcessError::Io(e.to_string()))? };
        child.disarm();
        let outcome = ExitOutcome { exit_code: exit_code(status), stderr_tail: tail.as_string() };
        if outcome.exit_code != 0 { return Err(ProcessError::NonZeroExit { code: outcome.exit_code, stderr_tail: outcome.stderr_tail }); }
        Ok(outcome)
    }.await;
    if result.is_err() {
        if let Some(pgid) = pgid {
            terminate_process_group(pgid, req.kill_grace, clock.as_ref()).await;
        }
        let _ = child.kill().await;
        if child.wait().await.is_ok() {
            child.disarm();
        }
    }
    result
}
