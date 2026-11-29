#![forbid(unsafe_code)]
//! Injectable, bounded execution of JavaScript for Automation.

use noko_plugin_apple_core::AppleError;
use std::{future::Future, pin::Pin};

/// Result of running an automation script.
#[derive(Debug, thiserror::Error)]
pub enum OsaError {
    #[error(transparent)]
    Platform(#[from] AppleError),
    #[error(transparent)]
    Process(#[from] noko_procrun::ProcrunError),
    #[error("automation failed with status {exit_code}")]
    Failed {
        exit_code: i32,
        stderr: Vec<u8>,
        signaled: bool,
    },
    #[error("automation output was truncated")]
    Truncated,
    #[error("automation output is not UTF-8")]
    InvalidUtf8,
}

/// A dependency that can be replaced by a fake in tests.
pub trait OsaRunner: Send + Sync {
    fn run<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>>;
}

/// Marker emitted by JXA immediately before a write is attempted.
pub const WRITE_MARKER: &str = "appleGatewayWillWrite";

/// Prefix a write script with a function emitting its dispatch marker to stderr.
#[must_use]
pub fn frame_write_script(script: &str) -> String {
    format!(
        "function appleGatewayWillWrite() {{ console.log('appleGatewayWillWrite'); }}\n{script}"
    )
}

/// The operating-system OSA adapter.
#[derive(Debug, Default)]
pub struct SystemOsaRunner;

impl OsaRunner for SystemOsaRunner {
    fn run<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
        #[cfg(target_os = "macos")]
        {
            use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
            use tokio_util::sync::CancellationToken;
            Box::pin(async move {
                let mut spec = CommandSpec::new("/usr/bin/osascript");
                spec.args = vec!["-l".into(), "JavaScript".into(), "-e".into(), script.into()];
                spec.inherit_env = false;
                spec.stdout_limit = Some(1024 * 1024);
                spec.stderr_limit = Some(1024 * 1024);
                spec.output_limit = Some(2 * 1024 * 1024);
                spec.deadline = Some(chrono::Utc::now() + chrono::Duration::seconds(30));
                let output = SystemProcessRunner
                    .run(spec, CancellationToken::new())
                    .await?;
                if output.truncated {
                    return Err(OsaError::Truncated);
                }
                if output.exit_code != 0 || output.signaled {
                    return Err(OsaError::Failed {
                        exit_code: output.exit_code,
                        stderr: output.stderr,
                        signaled: output.signaled,
                    });
                }
                String::from_utf8(output.stdout).map_err(|_| OsaError::InvalidUtf8)
            })
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = script;
            Box::pin(async { Err(AppleError::PlatformUnavailable.into()) })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn write_marker_is_available_before_script_body() {
        let framed = frame_write_script("appleGatewayWillWrite(); doWrite();");
        assert!(framed.starts_with("function appleGatewayWillWrite()"));
        assert!(framed.ends_with("appleGatewayWillWrite(); doWrite();"));
    }

    #[cfg(not(target_os = "macos"))]
    #[tokio::test]
    async fn non_macos_is_a_typed_stub() {
        assert!(matches!(
            SystemOsaRunner.run("1").await,
            Err(OsaError::Platform(AppleError::PlatformUnavailable))
        ));
    }
}
