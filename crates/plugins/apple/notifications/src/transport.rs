use crate::NotifierTransport;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_notifier_helper::{
    self as helper, Operation, PROTOCOL_VERSION, Request, Response,
};
use noko_plugin_apple_osa::OsaRunner;
use std::path::{Path, PathBuf};

/// A chosen helper executable, discovered from caller-supplied directories.
pub struct HelperTransport {
    path: PathBuf,
}
impl HelperTransport {
    pub fn discover(configured: Option<&Path>, prefix: &Path, home: &Path) -> Option<Self> {
        helper::helper_candidates(configured, prefix, home)
            .into_iter()
            .map(|path| {
                if path.extension().is_some_and(|ext| ext == "app") {
                    path.join("Contents/MacOS/NokoAppleNotifier")
                } else {
                    path
                }
            })
            .find(|path| path.is_file())
            .map(|path| Self { path })
    }
    pub fn new(path: PathBuf) -> Self {
        Self { path }
    }
}
impl NotifierTransport for HelperTransport {
    fn call(&self, request: &Request) -> Result<Response, AppleError> {
        #[cfg(not(target_os = "macos"))]
        {
            let _ = (&self.path, request);
            Err(AppleError::PlatformUnavailable)
        }
        #[cfg(target_os = "macos")]
        {
            use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, SystemProcessRunner};
            use tokio_util::sync::CancellationToken;
            let mut spec = CommandSpec::new(&self.path);
            spec.stdin = Some(serde_json::to_vec(request).map_err(|_| AppleError::NativeFailure)?);
            spec.inherit_env = false;
            spec.deadline =
                Some((std::time::SystemTime::now() + std::time::Duration::from_secs(30)).into());
            spec.stdout_limit = Some(1024 * 1024);
            spec.stderr_limit = Some(1024 * 1024);
            spec.output_limit = Some(2 * 1024 * 1024);
            let write = matches!(
                request.operation,
                Operation::Post | Operation::Dismiss | Operation::DismissAll
            );
            std::thread::scope(|s| {
                s.spawn(move || {
                let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().map_err(|_| AppleError::NativeFailure)?;
                let output = rt.block_on(SystemProcessRunner.run(spec, CancellationToken::new())).map_err(|err| {
                    let transient = matches!(&err, ProcrunError::Launch(e) if matches!(e.raw_os_error(), Some(libc::EAGAIN | libc::ENOMEM)));
                    let code = if write && !matches!(err, ProcrunError::Launch(_)) { ErrorCode::WriteOutcomeUnknown } else { ErrorCode::HelperUnavailable };
                    AppleError::coded(code, "Notification helper failed").with_detail("retryEligible", transient.to_string())
                })?;
                if output.exit_code != 0 || output.signaled || output.truncated { return Err(AppleError::coded(if write { ErrorCode::WriteOutcomeUnknown } else { ErrorCode::HelperUnavailable }, "Notification helper failed")); }
                helper::decode_response(&output.stdout).map_err(|_| AppleError::coded(if write { ErrorCode::WriteOutcomeUnknown } else { ErrorCode::HelperUnavailable }, "Invalid notification helper response"))
            }).join().map_err(|_| AppleError::NativeFailure)?
            })
        }
    }
}
/// Fallback for posting through JavaScript for Automation.
pub struct OsaFallbackTransport<'a> {
    runner: &'a dyn OsaRunner,
}
impl<'a> OsaFallbackTransport<'a> {
    pub fn new(runner: &'a dyn OsaRunner) -> Self {
        Self { runner }
    }
}
impl NotifierTransport for OsaFallbackTransport<'_> {
    fn call(&self, request: &Request) -> Result<Response, AppleError> {
        if request.operation != Operation::Post {
            return Err(AppleError::coded(
                ErrorCode::UnsupportedOperation,
                "Operation requires the notification helper",
            ));
        }
        let get = |name: &str| {
            request
                .arguments
                .get(name)
                .and_then(|v| v.as_str())
                .ok_or_else(|| {
                    AppleError::coded(ErrorCode::InvalidArgument, "Title and body are required")
                })
        };
        let title = serde_json::to_string(get("title")?).map_err(|_| AppleError::NativeFailure)?;
        let body = serde_json::to_string(get("body")?).map_err(|_| AppleError::NativeFailure)?;
        let script = format!(
            "const app = Application.currentApplication(); app.includeStandardAdditions = true; app.displayNotification({body}, {{withTitle: {title}}});"
        );
        std::thread::scope(|scope| {
            scope
                .spawn(|| {
                    let rt = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .map_err(|_| AppleError::NativeFailure)?;
                    rt.block_on(self.runner.run(&script))
                        .map_err(|error| match error {
                            noko_plugin_apple_osa::OsaError::Platform(e) => e,
                            _ => AppleError::coded(
                                ErrorCode::WriteOutcomeUnknown,
                                "Notification outcome is unknown",
                            ),
                        })?;
                    Ok(Response {
                        protocol_version: PROTOCOL_VERSION,
                        ok: true,
                        result: None,
                        error: None,
                    })
                })
                .join()
                .map_err(|_| AppleError::NativeFailure)?
        })
    }
}
