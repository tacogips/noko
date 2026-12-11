#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use std::path::{Path, PathBuf};

use noko_fsafe::Container;
use noko_plugin_anydoc_core::{ErrorKind, Format};
use noko_procrun::{CommandSpec, ProcessRunner, RunResult, TerminationProfile};
use tokio_util::sync::CancellationToken;

const MAX_INPUT: usize = 256_000_000;
const MAX_OUTPUT: u64 = 8_000_000;

/// Operator-configured executable. Document paths are never passed to this backend.
pub struct ExternalEngine<R> {
    binary: PathBuf,
    temporary_directory: PathBuf,
    runner: R,
}

impl<R: ProcessRunner> ExternalEngine<R> {
    pub fn new(
        binary: PathBuf,
        temporary_directory: PathBuf,
        runner: R,
        allowlist: &[PathBuf],
    ) -> Result<Self, ErrorKind> {
        if !is_operator_path(&binary, allowlist) || !temporary_directory.is_absolute() {
            return Err(ErrorKind::InvalidArgument);
        }
        Ok(Self {
            binary,
            temporary_directory,
            runner,
        })
    }

    fn command(&self) -> CommandSpec {
        let mut command = CommandSpec::new(&self.binary);
        command.inherit_env = false;
        command.termination = TerminationProfile::KillGroupAlways;
        command.stdout_limit = Some(MAX_OUTPUT);
        command.stderr_limit = Some(64_000);
        command.output_limit = Some(MAX_OUTPUT + 64_000);
        command
    }

    async fn run(
        &self,
        command: CommandSpec,
        cancel: CancellationToken,
    ) -> Result<RunResult, ErrorKind> {
        let result = self
            .runner
            .run(command, cancel)
            .await
            .map_err(|_| ErrorKind::Io)?;
        if result.truncated {
            return Err(ErrorKind::ResourceLimit);
        }
        if result.exit_code != 0 || result.signaled {
            return Err(ErrorKind::Io);
        }
        Ok(result)
    }

    /// Converts previously validated bytes. The caller retains responsibility for its configured input limit.
    pub async fn convert(
        &self,
        input: &[u8],
        format: Format,
        cancel: CancellationToken,
    ) -> Result<String, ErrorKind> {
        if input.len() > MAX_INPUT {
            return Err(ErrorKind::ResourceLimit);
        }
        let mut version = self.command();
        version.args.push("--version".into());
        let result = self.run(version, cancel.clone()).await?;
        let version_text = std::str::from_utf8(&result.stdout).map_err(|_| ErrorKind::Malformed)?;
        if !valid_version(version_text) {
            return Err(ErrorKind::InvalidArgument);
        }

        let container = Container::create(&self.temporary_directory, "noko-anydoc-")
            .map_err(|_| ErrorKind::Io)?;
        let mut guard = ContainerGuard(Some(container));
        let container = guard.0.as_ref().ok_or(ErrorKind::Internal)?;
        container
            .root()
            .write_atomic("input", input, 0o600)
            .map_err(|_| ErrorKind::Io)?;
        container
            .require_identity()
            .map_err(|_| ErrorKind::PolicyBlocked)?;
        let file = container.path().join("input");
        let file = file.to_str().ok_or(ErrorKind::InvalidArgument)?;
        let mut command = self.command();
        command.args = vec![
            "convert".into(),
            file.into(),
            "--json".into(),
            "--format".into(),
            format_name(format).into(),
        ];
        let result = self.run(command, cancel).await;
        let cleanup = guard.destroy();
        let result = result?;
        cleanup?;
        let value: serde_json::Value =
            serde_json::from_slice(&result.stdout).map_err(|_| ErrorKind::Malformed)?;
        value
            .get("markdown")
            .and_then(serde_json::Value::as_str)
            .map(str::to_owned)
            .ok_or(ErrorKind::Malformed)
    }
}

struct ContainerGuard(Option<Container>);
impl ContainerGuard {
    fn destroy(&mut self) -> Result<(), ErrorKind> {
        self.0
            .take()
            .ok_or(ErrorKind::Internal)?
            .destroy()
            .map_err(|_| ErrorKind::Io)
    }
}
impl Drop for ContainerGuard {
    fn drop(&mut self) {
        if let Some(container) = self.0.take() {
            let _ = container.destroy();
        }
    }
}

fn valid_version(text: &str) -> bool {
    let text = text.trim();
    let Some((version, suffix)) = text.split_once(" (anydoc ") else {
        return false;
    };
    !version.is_empty()
        && !version.chars().any(char::is_whitespace)
        && suffix.strip_suffix(')') == Some(version)
}

fn format_name(format: Format) -> &'static str {
    match format {
        Format::Doc => "doc",
        Format::Docx => "docx",
        Format::Odt => "odt",
        Format::Pdf => "pdf",
        Format::Ppt => "ppt",
        Format::Pptx => "pptx",
        Format::Rtf => "rtf",
        Format::Epub => "epub",
        Format::Excel => "excel",
        Format::Ods => "ods",
        Format::Odp => "odp",
        Format::Csv => "csv",
    }
}

/// Returns whether an absolute executable is explicitly allowlisted.
pub fn is_operator_path(path: &Path, allowlist: &[PathBuf]) -> bool {
    path.is_absolute() && allowlist.iter().any(|allowed| allowed == path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_procrun::ProcrunError;
    use std::{future::Future, pin::Pin, sync::Mutex};

    struct Mock {
        seen: Mutex<Vec<Vec<String>>>,
    }
    impl ProcessRunner for Mock {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                assert!(!spec.inherit_env);
                self.seen.lock().unwrap().push(spec.args.clone());
                if spec.args == ["--version"] {
                    return Ok(RunResult {
                        stdout: b"1.2.3 (anydoc 1.2.3)\n".to_vec(),
                        ..RunResult::default()
                    });
                }
                assert_eq!(std::fs::read(&spec.args[1]).unwrap(), b"validated");
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    assert_eq!(
                        std::fs::metadata(&spec.args[1])
                            .unwrap()
                            .permissions()
                            .mode()
                            & 0o777,
                        0o600
                    );
                    let parent = Path::new(&spec.args[1]).parent().unwrap();
                    assert_eq!(
                        std::fs::metadata(parent).unwrap().permissions().mode() & 0o777,
                        0o700
                    );
                }
                Ok(RunResult {
                    stdout: br#"{"markdown":"converted"}"#.to_vec(),
                    ..RunResult::default()
                })
            })
        }
    }

    #[tokio::test]
    async fn stages_only_bytes_and_removes_container() {
        let temp = tempfile::tempdir().unwrap();
        let runner = Mock {
            seen: Mutex::new(Vec::new()),
        };
        let engine = ExternalEngine::new(
            "/operator/anydoc".into(),
            temp.path().into(),
            runner,
            &["/operator/anydoc".into()],
        )
        .unwrap();
        assert_eq!(
            engine
                .convert(b"validated", Format::Csv, CancellationToken::new())
                .await,
            Ok("converted".into())
        );
        assert_eq!(std::fs::read_dir(temp.path()).unwrap().count(), 0);
        assert_eq!(engine.runner.seen.lock().unwrap().len(), 2);
    }

    enum FailureMode {
        Exit,
        Malformed,
        Cancelled,
        Pending,
    }

    struct FailingRunner(FailureMode);
    impl ProcessRunner for FailingRunner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                if spec.args == ["--version"] {
                    return Ok(RunResult {
                        stdout: b"1.2.3 (anydoc 1.2.3)".to_vec(),
                        ..RunResult::default()
                    });
                }
                assert_eq!(std::fs::read(&spec.args[1]).unwrap(), b"validated");
                match self.0 {
                    FailureMode::Exit => Ok(RunResult {
                        exit_code: 1,
                        ..RunResult::default()
                    }),
                    FailureMode::Malformed => Ok(RunResult {
                        stdout: b"invalid json".to_vec(),
                        ..RunResult::default()
                    }),
                    FailureMode::Cancelled => {
                        cancel.cancelled().await;
                        Err(ProcrunError::Cancelled)
                    }
                    FailureMode::Pending => std::future::pending().await,
                }
            })
        }
    }

    #[tokio::test]
    async fn cleans_container_on_failure_and_cancellation() {
        for (mode, expected) in [
            (FailureMode::Exit, ErrorKind::Io),
            (FailureMode::Malformed, ErrorKind::Malformed),
            (FailureMode::Cancelled, ErrorKind::Io),
        ] {
            let temp = tempfile::tempdir().unwrap();
            let engine = ExternalEngine::new(
                "/operator/anydoc".into(),
                temp.path().into(),
                FailingRunner(mode),
                &["/operator/anydoc".into()],
            )
            .unwrap();
            let cancel = CancellationToken::new();
            cancel.cancel();
            assert_eq!(
                engine.convert(b"validated", Format::Csv, cancel).await,
                Err(expected)
            );
            assert_eq!(std::fs::read_dir(temp.path()).unwrap().count(), 0);
        }
    }

    #[tokio::test]
    async fn cleans_container_when_conversion_future_is_dropped() {
        let temp = tempfile::tempdir().unwrap();
        let engine = ExternalEngine::new(
            "/operator/anydoc".into(),
            temp.path().into(),
            FailingRunner(FailureMode::Pending),
            &["/operator/anydoc".into()],
        )
        .unwrap();
        {
            let future = engine.convert(b"validated", Format::Csv, CancellationToken::new());
            tokio::pin!(future);
            tokio::select! {
                _ = &mut future => panic!("conversion unexpectedly finished"),
                _ = tokio::time::sleep(std::time::Duration::from_millis(20)) => {},
            }
            assert_eq!(std::fs::read_dir(temp.path()).unwrap().count(), 1);
        }
        assert_eq!(std::fs::read_dir(temp.path()).unwrap().count(), 0);
    }

    #[test]
    fn version_and_absolute_path_are_required() {
        assert!(valid_version("1.2.3 (anydoc 1.2.3)\n"));
        assert!(!valid_version("1.2.3 (anydoc 2.0.0)"));
        assert!(!is_operator_path(Path::new("anydoc"), &["anydoc".into()]));
        assert!(!is_operator_path(Path::new("/unlisted/tool"), &[]));
        assert!(is_operator_path(
            Path::new("/operator/anydoc"),
            &["/operator/anydoc".into()]
        ));
    }
}
