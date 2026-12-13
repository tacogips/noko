//! Bounded command and file access for subscription usage providers.
use super::{
    UsageCommandOutput, UsageCommandRunner, UsageCommandSpec, UsageErrorCode, UsageFetchError,
    UsageFileReader,
};
use crate::{
    core::ChildEnvironment,
    driver::proc::{ProcessGroupGuard, spawn_piped_group, terminate_process_group},
    executor::BoxFuture,
};
use std::{
    fs,
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio_util::sync::CancellationToken;

fn failure(code: UsageErrorCode, message: &'static str) -> UsageFetchError {
    UsageFetchError {
        code,
        message: message.into(),
    }
}

#[derive(Default)]
pub struct DefaultUsageFileReader;
impl UsageFileReader for DefaultUsageFileReader {
    fn read_bounded(&self, path: &Path, max_bytes: usize) -> Result<Vec<u8>, UsageFetchError> {
        let file = fs::File::open(path)
            .map_err(|_| failure(UsageErrorCode::CredentialsUnreadable, "file unavailable"))?;
        let mut result = Vec::new();
        file.take(max_bytes.saturating_add(1) as u64)
            .read_to_end(&mut result)
            .map_err(|_| failure(UsageErrorCode::CredentialsUnreadable, "file unreadable"))?;
        if result.len() > max_bytes {
            return Err(failure(
                UsageErrorCode::InvalidResponse,
                "file exceeds size limit",
            ));
        }
        Ok(result)
    }
    fn read_tail_bounded(&self, path: &Path, max_bytes: usize) -> Result<Vec<u8>, UsageFetchError> {
        let mut file = fs::File::open(path)
            .map_err(|_| failure(UsageErrorCode::CredentialsUnreadable, "file unavailable"))?;
        let len = file
            .metadata()
            .map_err(|_| {
                failure(
                    UsageErrorCode::CredentialsUnreadable,
                    "file metadata unavailable",
                )
            })?
            .len();
        let offset = len.saturating_sub(max_bytes as u64);
        file.seek(SeekFrom::Start(offset))
            .map_err(|_| failure(UsageErrorCode::CredentialsUnreadable, "file seek failed"))?;
        let mut result = Vec::new();
        file.take(max_bytes as u64)
            .read_to_end(&mut result)
            .map_err(|_| failure(UsageErrorCode::CredentialsUnreadable, "file unreadable"))?;
        if offset > 0 {
            let start = result
                .iter()
                .position(|b| *b == b'\n')
                .map_or(result.len(), |n| n + 1);
            result.drain(..start);
        }
        Ok(result)
    }
    fn list_jsonl_by_mtime_desc(
        &self,
        dir: &Path,
        max_files: usize,
    ) -> Result<Vec<PathBuf>, UsageFetchError> {
        let mut dirs = vec![dir.to_owned()];
        let mut files = Vec::new();
        let mut visited = 0usize;
        while let Some(dir) = dirs.pop() {
            let entries = fs::read_dir(dir).map_err(|_| {
                failure(
                    UsageErrorCode::CredentialsUnreadable,
                    "session directory unavailable",
                )
            })?;
            for entry in entries {
                visited += 1;
                if visited > 10_000 {
                    return Err(failure(
                        UsageErrorCode::InvalidResponse,
                        "session directory exceeds entry limit",
                    ));
                }
                let entry = entry.map_err(|_| {
                    failure(
                        UsageErrorCode::CredentialsUnreadable,
                        "session directory unreadable",
                    )
                })?;
                let kind = entry.file_type().map_err(|_| {
                    failure(
                        UsageErrorCode::CredentialsUnreadable,
                        "session entry unreadable",
                    )
                })?;
                if kind.is_dir() {
                    dirs.push(entry.path());
                } else if kind.is_file() && entry.path().extension().is_some_and(|e| e == "jsonl") {
                    let modified = entry.metadata().and_then(|m| m.modified()).map_err(|_| {
                        failure(
                            UsageErrorCode::CredentialsUnreadable,
                            "session metadata unreadable",
                        )
                    })?;
                    files.push((modified, entry.path()));
                    files.sort_by_key(|a| std::cmp::Reverse(a.0));
                    files.truncate(max_files);
                }
            }
        }
        Ok(files.into_iter().map(|(_, p)| p).collect())
    }
}

pub struct DefaultUsageCommandRunner {
    clock: std::sync::Arc<dyn noko_clock::Clock>,
}
impl DefaultUsageCommandRunner {
    pub fn new(clock: std::sync::Arc<dyn noko_clock::Clock>) -> Self {
        Self { clock }
    }
}
struct TempDir(PathBuf);
impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
impl UsageCommandRunner for DefaultUsageCommandRunner {
    fn run<'a>(
        &'a self,
        spec: UsageCommandSpec,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<UsageCommandOutput, UsageFetchError>> {
        Box::pin(async move {
            if cancel.is_cancelled() {
                return Err(failure(UsageErrorCode::Cancelled, "cancelled"));
            }
            let temp = if spec.cwd.is_none() {
                let base = spec
                    .env
                    .get("TMPDIR")
                    .map(PathBuf::from)
                    .unwrap_or_else(|| PathBuf::from("/tmp"));
                let path = base.join(format!("noko-usage-{}", uuid::Uuid::new_v4()));
                #[cfg(unix)]
                let created = {
                    use std::os::unix::fs::DirBuilderExt;
                    fs::DirBuilder::new().mode(0o700).create(&path)
                };
                #[cfg(not(unix))]
                let created = fs::create_dir(&path);
                created.map_err(|_| {
                    failure(
                        UsageErrorCode::InvalidResponse,
                        "cannot create usage directory",
                    )
                })?;
                Some(TempDir(path))
            } else {
                None
            };
            let cwd = spec
                .cwd
                .as_deref()
                .or_else(|| temp.as_ref().map(|t| t.0.as_path()));
            let mut env = spec.env.clone();
            env.insert("NO_COLOR".into(), "1".into());
            let (child, pgid) = spawn_piped_group(
                &spec.executable,
                &spec.args,
                cwd,
                &env,
                &ChildEnvironment::new(),
            )
            .map_err(|_| {
                failure(
                    UsageErrorCode::CliMissing,
                    "usage command could not be started",
                )
            })?;
            let mut child = ProcessGroupGuard::new(child, pgid);
            let mut stdout = child
                .stdout
                .take()
                .ok_or_else(|| failure(UsageErrorCode::InvalidResponse, "missing stdout"))?;
            let mut stderr = child
                .stderr
                .take()
                .ok_or_else(|| failure(UsageErrorCode::InvalidResponse, "missing stderr"))?;
            let mut out = Vec::new();
            let mut err = Vec::new();
            let mut out_open = true;
            let mut err_open = true;
            let mut out_buf = [0u8; 4096];
            let mut err_buf = [0u8; 4096];
            let deadline = tokio::time::Instant::now()
                + spec
                    .timeout
                    .clamp(Duration::from_secs(1), Duration::from_secs(120));
            let timeout = self.clock.sleep(
                spec.timeout
                    .clamp(Duration::from_secs(1), Duration::from_secs(120)),
            );
            tokio::pin!(timeout);
            let mut status = None;
            let mut exit = None;
            let mut poll = Box::pin(self.clock.sleep(Duration::from_millis(50)));
            let result: Result<(), UsageFetchError> = async {
            loop {
                tokio::select! {
                    _ = cancel.cancelled() => return Err(failure(UsageErrorCode::Cancelled, "cancelled")),
                    _ = &mut timeout => return Err(failure(UsageErrorCode::Timeout, "usage command timed out")),
                    read = stdout.read(&mut out_buf), if out_open => {
                        let n = read.map_err(|_| failure(UsageErrorCode::InvalidResponse, "stdout read failed"))?;
                        if n == 0 { out_open = false; } else { out.extend_from_slice(&out_buf[..n]); }
                        if out.len() > spec.max_output_bytes { return Err(failure(UsageErrorCode::InvalidResponse, "stdout exceeds size limit")); }
                    },
                    read = stderr.read(&mut err_buf), if err_open => {
                        let n = read.map_err(|_| failure(UsageErrorCode::InvalidResponse, "stderr read failed"))?;
                        if n == 0 { err_open = false; } else { err.extend_from_slice(&err_buf[..n]); }
                        if err.len() > spec.max_output_bytes { return Err(failure(UsageErrorCode::InvalidResponse, "stderr exceeds size limit")); }
                    },
                    result = child.wait(), if exit.is_none() => {
                        exit = Some(result.map_err(|_| failure(UsageErrorCode::InvalidResponse, "usage command wait failed"))?);
                        child.disarm();
                    },
                    _ = &mut poll, if spec.watch_status_file.is_some() => {
                        poll.set(self.clock.sleep(Duration::from_millis(50)));
                        if let Some(path) = &spec.watch_status_file {
                            let path = if path.is_absolute() { path.clone() } else { cwd.unwrap_or(Path::new(".")).join(path) };
                            if path.exists() {
                                let bytes = DefaultUsageFileReader.read_bounded(&path, 1_048_576)?;
                                if serde_json::from_slice::<serde_json::Value>(&bytes).is_ok_and(|v| super::gemini::is_valid_antigravity_status(&v)) {
                                    status = Some(bytes);
                                    if let Some(mut stdin) = child.stdin.take() { let _ = stdin.write_all(&[4]).await; let _ = stdin.shutdown().await; }
                                    break;
                                }
                            }
                        }
                    },
                }
                if exit.is_some() && !out_open && !err_open {
                    if let Some(path) = &spec.watch_status_file {
                        let path = if path.is_absolute() {
                            path.clone()
                        } else {
                            cwd.unwrap_or(Path::new(".")).join(path)
                        };
                        if path.exists() {
                            let bytes = DefaultUsageFileReader.read_bounded(&path, 1_048_576)?;
                            if serde_json::from_slice::<serde_json::Value>(&bytes)
                                .is_ok_and(|v| super::gemini::is_valid_antigravity_status(&v))
                            {
                                status = Some(bytes);
                            }
                        }
                    }
                    break;
                }
            }
            Ok(())
            }.await;
            if (result.is_err() || status.is_some()) && exit.is_none() {
                if let Some(pgid) = child.pgid() {
                    let grace = Duration::from_millis(100)
                        .min(deadline.saturating_duration_since(tokio::time::Instant::now()));
                    terminate_process_group(pgid, grace, self.clock.as_ref()).await;
                }
                let _ = child.kill().await;
                if child.wait().await.is_ok() {
                    child.disarm();
                }
            }
            result?;
            let exit_code = exit.and_then(|e| e.code());
            let success = status.is_some() || exit_code == Some(0);
            Ok(UsageCommandOutput {
                success,
                exit_code,
                stdout: out,
                stderr: err,
                status_file: status,
            })
        })
    }
}
