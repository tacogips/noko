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
        stdout: Vec<u8>,
        stderr: Vec<u8>,
        signaled: bool,
    },
    #[error("automation output was truncated")]
    Truncated,
    #[error("automation output is not UTF-8")]
    InvalidUtf8,
}

/// Classify failure without assuming a write was not dispatched.
#[must_use]
pub fn classify_osa_error(
    err: &OsaError,
    saw_write_marker: bool,
) -> (
    noko_plugin_apple_core::AppleWriteFailure,
    noko_plugin_apple_core::ErrorCode,
) {
    use noko_plugin_apple_core::{AppleWriteFailure, ErrorCode};
    let saw_write_marker = saw_write_marker
        || matches!(err, OsaError::Failed { stdout, stderr, .. } if String::from_utf8_lossy(stdout).contains(WRITE_MARKER) || String::from_utf8_lossy(stderr).contains(WRITE_MARKER));
    let (transient, code) = match err {
        OsaError::Process(noko_procrun::ProcrunError::Launch(source)) => (
            matches!(source.raw_os_error(), Some(libc::EAGAIN | libc::ENOMEM)),
            ErrorCode::AppUnavailable,
        ),
        OsaError::Process(noko_procrun::ProcrunError::Timeout) => (false, ErrorCode::Timeout),
        OsaError::Failed {
            stderr,
            signaled: false,
            ..
        } => {
            let text = String::from_utf8_lossy(stderr);
            let transient = text
                .split(|c: char| !c.is_ascii_digit() && c != '-')
                .any(|part| matches!(part, "-1712" | "-600" | "-609"));
            let timeout = text
                .split(|c: char| !c.is_ascii_digit() && c != '-')
                .any(|part| part == "-1712");
            let code = if timeout {
                ErrorCode::AppleEventTimeout
            } else {
                ErrorCode::AppUnavailable
            };
            (transient, code)
        }
        OsaError::Platform(error) => (false, error.code()),
        _ => (false, ErrorCode::NativeFailure),
    };
    let proved = transient && !saw_write_marker;
    (
        AppleWriteFailure {
            definitely_not_dispatched: proved,
            transient: proved,
        },
        code,
    )
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OsaOutput {
    pub stdout: String,
    pub stderr: String,
    pub saw_write_marker: bool,
}

/// A dependency that can be replaced by a fake in tests.
pub trait OsaRunner: Send + Sync {
    fn run<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>>;
    fn run_with_evidence<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<OsaOutput, OsaError>> + Send + 'a>> {
        Box::pin(async move {
            let stdout = self.run(script).await?;
            let saw_write_marker = stdout.contains(WRITE_MARKER);
            Ok(OsaOutput {
                stdout,
                stderr: String::new(),
                saw_write_marker,
            })
        })
    }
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
        Box::pin(async move { Ok(self.run_with_evidence(script).await?.stdout) })
    }
    fn run_with_evidence<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<OsaOutput, OsaError>> + Send + 'a>> {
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
                        stdout: output.stdout,
                        stderr: output.stderr,
                        signaled: output.signaled,
                    });
                }
                let stdout = String::from_utf8(output.stdout).map_err(|_| OsaError::InvalidUtf8)?;
                let stderr = String::from_utf8(output.stderr).map_err(|_| OsaError::InvalidUtf8)?;
                let saw_write_marker =
                    stdout.contains(WRITE_MARKER) || stderr.contains(WRITE_MARKER);
                Ok(OsaOutput {
                    stdout,
                    stderr,
                    saw_write_marker,
                })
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
    fn classification_requires_pre_marker_evidence() {
        for number in ["-1712", "-600", "-609"] {
            let error = OsaError::Failed {
                exit_code: 1,
                stdout: Vec::new(),
                stderr: format!("error {number}").into_bytes(),
                signaled: false,
            };
            let proof = classify_osa_error(&error, false).0;
            assert!(proof.definitely_not_dispatched && proof.transient);
            assert!(!classify_osa_error(&error, true).0.definitely_not_dispatched);
        }
        let error = OsaError::Failed {
            exit_code: 1,
            stdout: Vec::new(),
            stderr: b"error -1712".to_vec(),
            signaled: false,
        };
        assert!(
            classify_osa_error(&error, false)
                .0
                .definitely_not_dispatched
        );
        assert!(!classify_osa_error(&error, true).0.definitely_not_dispatched);
        let error = OsaError::Failed {
            exit_code: 1,
            stdout: Vec::new(),
            stderr: b"appleGatewayWillWrite error -600".to_vec(),
            signaled: false,
        };
        assert!(
            !classify_osa_error(&error, false)
                .0
                .definitely_not_dispatched
        );
        for code in [libc::EAGAIN, libc::ENOMEM] {
            let launch = OsaError::Process(noko_procrun::ProcrunError::Launch(
                std::io::Error::from_raw_os_error(code),
            ));
            assert!(
                classify_osa_error(&launch, false)
                    .0
                    .definitely_not_dispatched
            );
            assert!(
                !classify_osa_error(&launch, true)
                    .0
                    .definitely_not_dispatched
            );
        }
        let stdout_marker = OsaError::Failed {
            exit_code: 1,
            stdout: WRITE_MARKER.as_bytes().to_vec(),
            stderr: b"error -600".to_vec(),
            signaled: false,
        };
        assert!(
            !classify_osa_error(&stdout_marker, false)
                .0
                .definitely_not_dispatched
        );
        let error = OsaError::Process(noko_procrun::ProcrunError::Timeout);
        assert!(
            !classify_osa_error(&error, false)
                .0
                .definitely_not_dispatched
        );
    }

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
