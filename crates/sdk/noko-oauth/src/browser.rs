use crate::OAuthError;
use noko_clock::Clock;
use noko_tool_kit::{EnvMap, ProgressWriter};
use std::{future::Future, pin::Pin, process::Stdio, time::Duration};
use tokio_util::sync::CancellationToken;
pub trait ProcessSpawner: Send + Sync {
    fn spawn_and_detach<'a>(
        &'a self,
        program: &'a str,
        args: &'a [String],
        env: &'a EnvMap,
        clock: &'a dyn Clock,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + 'a>>;
}
pub struct TokioProcessSpawner;
impl ProcessSpawner for TokioProcessSpawner {
    fn spawn_and_detach<'a>(
        &'a self,
        program: &'a str,
        args: &'a [String],
        env: &'a EnvMap,
        clock: &'a dyn Clock,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + 'a>> {
        Box::pin(async move {
            if cancel.is_cancelled() {
                return Err(OAuthError::Cancelled);
            }
            let mut child = tokio::process::Command::new(program)
                .args(args)
                .env_clear()
                .envs(env)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .kill_on_drop(false)
                .spawn()
                .map_err(|e| OAuthError::Io(e.to_string()))?;
            tokio::select! { biased;
                () = cancel.cancelled() => { let _ = child.kill().await; let _ = child.wait().await; Err(OAuthError::Cancelled) },
                result = child.wait() => { let status = result.map_err(|e| OAuthError::Io(e.to_string()))?; if status.success() { Ok(()) } else { Err(OAuthError::Io(format!("browser launcher exited: {status}"))) } },
                () = clock.sleep(Duration::from_millis(500)) => Ok(()),
            }
        })
    }
}
pub trait BrowserOpener: Send + Sync {
    fn present<'a>(
        &'a self,
        url: &'a str,
        env: &'a EnvMap,
        no_open: bool,
        progress: &'a mut dyn ProgressWriter,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + 'a>>;
}
pub struct PlatformBrowserOpener<S> {
    pub spawner: S,
    pub clock: Box<dyn Clock>,
}
impl<S: ProcessSpawner> BrowserOpener for PlatformBrowserOpener<S> {
    fn present<'a>(
        &'a self,
        url: &'a str,
        env: &'a EnvMap,
        no_open: bool,
        progress: &'a mut dyn ProgressWriter,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + 'a>> {
        Box::pin(async move {
            let parsed = url::Url::parse(url)
                .map_err(|_| OAuthError::InvalidInput("invalid browser URL".into()))?;
            if !matches!(parsed.scheme(), "http" | "https")
                || !(url.starts_with("http://") || url.starts_with("https://"))
            {
                return Err(OAuthError::InvalidInput("invalid browser URL".into()));
            }
            if no_open {
                progress.write_progress(&format!("{url}\n"));
                return Ok(());
            }
            let program = resolve_browser(env)?;
            self.spawner
                .spawn_and_detach(
                    &program,
                    &[url.to_owned()],
                    env,
                    self.clock.as_ref(),
                    cancel,
                )
                .await
        })
    }
}
#[cfg(target_os = "macos")]
fn resolve_browser(_env: &EnvMap) -> Result<String, OAuthError> {
    Ok("/usr/bin/open".into())
}
#[cfg(target_os = "linux")]
fn resolve_browser(env: &EnvMap) -> Result<String, OAuthError> {
    use std::os::unix::fs::PermissionsExt;
    env.get("PATH")
        .into_iter()
        .flat_map(|path| path.split(':'))
        .filter(|dir| !dir.is_empty())
        .map(|dir| std::path::Path::new(dir).join("xdg-open"))
        .find(|path| {
            std::fs::metadata(path)
                .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        })
        .map(|path| path.to_string_lossy().into_owned())
        .ok_or(OAuthError::BrowserUnavailable)
}
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn resolve_browser(_env: &EnvMap) -> Result<String, OAuthError> {
    Err(OAuthError::BrowserUnavailable)
}
