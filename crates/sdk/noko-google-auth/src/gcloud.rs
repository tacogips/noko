//! Isolated execution of the Google Cloud CLI.
use crate::env::gcloud_executable_override;
use noko_tool_kit::EnvMap;
use std::{
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
    process::Stdio,
    time::Duration,
};
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio_util::sync::CancellationToken;

/// Errors omit process output, which may contain credentials.
#[derive(Debug, thiserror::Error)]
pub enum ProcessError {
    #[error("Google CLI executable is unavailable")]
    Executable,
    #[error("Google CLI process failed")]
    Io(#[source] std::io::Error),
    #[error("Google CLI timed out")]
    Timeout,
    #[error("Google CLI cancelled")]
    Cancelled,
    #[error("Google CLI output exceeded its limit")]
    OutputTooLarge,
}

/// Buffered noninteractive output and exit status.
#[derive(Debug, PartialEq, Eq)]
pub struct ProcessOutput {
    pub stdout: Vec<u8>,
    pub exit_code: i32,
}

/// Mockable process execution boundary.
pub trait ProcessRunner: Send + Sync {
    fn run<'a>(
        &'a self,
        args: &'a [String],
        env: &'a EnvMap,
        profile_dir: &'a Path,
        interactive: bool,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<ProcessOutput, ProcessError>> + Send + 'a>>;
}

/// Process runner backed by Tokio.
pub struct TokioProcessRunner;

#[cfg(unix)]
fn executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}
#[cfg(not(unix))]
fn executable(path: &Path) -> bool {
    path.is_file()
}

/// Resolve only from the supplied environment and validate any override.
pub fn resolve_executable(env: &EnvMap) -> Result<PathBuf, ProcessError> {
    if let Some(value) = gcloud_executable_override(env).map_err(|_| ProcessError::Executable)? {
        let path = PathBuf::from(value);
        return if path.is_absolute() && executable(&path) {
            Ok(path)
        } else {
            Err(ProcessError::Executable)
        };
    }
    env.get("PATH")
        .into_iter()
        .flat_map(|p| p.split(':'))
        .filter(|p| !p.is_empty())
        .map(|p| Path::new(p).join("gcloud"))
        .find(|p| executable(p))
        .ok_or(ProcessError::Executable)
}

/// Prepare an isolated child environment.
pub fn isolated_environment(env: &EnvMap, profile_dir: &Path) -> EnvMap {
    let mut child = env.clone();
    child.remove("GOOGLE_APPLICATION_CREDENTIALS");
    child.remove("CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE");
    child.insert(
        "CLOUDSDK_CONFIG".into(),
        profile_dir.join("gcloud").to_string_lossy().into_owned(),
    );
    child.insert("CLOUDSDK_CORE_LOG_HTTP".into(), "false".into());
    child.insert("CLOUDSDK_CORE_VERBOSITY".into(), "warning".into());
    child
}

async fn drain(mut stream: impl AsyncRead + Unpin) -> std::io::Result<(Vec<u8>, bool)> {
    let mut data = Vec::new();
    let mut excess = false;
    let mut buf = [0; 4096];
    loop {
        let n = stream.read(&mut buf).await?;
        if n == 0 {
            return Ok((data, excess));
        }
        let take = n.min(8192usize.saturating_sub(data.len()));
        data.extend_from_slice(&buf[..take]);
        excess |= take < n;
    }
}

#[cfg(unix)]
async fn terminate(child: &mut tokio::process::Child) {
    use rustix::{
        process::Pid,
        process::{Signal, kill_process_group},
    };
    let pid = child
        .id()
        .and_then(|p| i32::try_from(p).ok())
        .and_then(Pid::from_raw);
    if let Some(pid) = pid {
        let _ = kill_process_group(pid, Signal::TERM);
    }
    tokio::time::sleep(Duration::from_secs(2)).await;
    if let Some(pid) = pid {
        let _ = kill_process_group(pid, Signal::KILL);
    }
    let _ = child.wait().await;
}
#[cfg(not(unix))]
async fn terminate(child: &mut tokio::process::Child) {
    let _ = child.kill().await;
    let _ = child.wait().await;
}

impl ProcessRunner for TokioProcessRunner {
    fn run<'a>(
        &'a self,
        args: &'a [String],
        env: &'a EnvMap,
        profile_dir: &'a Path,
        interactive: bool,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<ProcessOutput, ProcessError>> + Send + 'a>> {
        Box::pin(async move {
            if cancel.is_cancelled() {
                return Err(ProcessError::Cancelled);
            }
            let program = resolve_executable(env)?;
            let mut command = tokio::process::Command::new(program);
            command
                .args(args)
                .env_clear()
                .envs(isolated_environment(env, profile_dir))
                .kill_on_drop(true);
            #[cfg(unix)]
            command.process_group(0);
            if interactive {
                command
                    .stdin(Stdio::inherit())
                    .stdout(Stdio::from(std::io::stderr()))
                    .stderr(Stdio::inherit());
            } else {
                command
                    .stdin(Stdio::null())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null());
            }
            let mut child = command.spawn().map_err(ProcessError::Io)?;
            let reader = child
                .stdout
                .take()
                .map(|stdout| tokio::spawn(drain(stdout)));
            let timeout = tokio::time::sleep(Duration::from_secs(30));
            tokio::pin!(timeout);
            let (stdout, excess) = match reader {
                Some(mut task) => tokio::select! {
                    biased;
                    () = cancel.cancelled() => { terminate(&mut child).await; task.abort(); return Err(ProcessError::Cancelled); }
                    () = &mut timeout => { terminate(&mut child).await; task.abort(); return Err(ProcessError::Timeout); }
                    result = &mut task => result.map_err(|_| ProcessError::Executable)?.map_err(ProcessError::Io)?,
                },
                None => (Vec::new(), false),
            };
            let status = tokio::select! {
                biased;
                () = cancel.cancelled() => { terminate(&mut child).await; return Err(ProcessError::Cancelled); }
                () = &mut timeout, if !interactive => { terminate(&mut child).await; return Err(ProcessError::Timeout); }
                result = child.wait() => result.map_err(ProcessError::Io)?,
            };
            if excess {
                return Err(ProcessError::OutputTooLarge);
            }
            Ok(ProcessOutput {
                stdout,
                exit_code: status.code().unwrap_or(1),
            })
        })
    }
}
