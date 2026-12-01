//! Host-owned local synthesis transports.
use noko_adapter::command_result::{
    AdmittedExecution, CommandLifecycle, run_admitted_with_custody,
};
use noko_procrun::{CommandSpec, ProcessRunner, TerminationProfile};
use noko_sandbox::AdmissionPool;
use noko_session::AdapterError;
use std::{
    path::PathBuf,
    sync::Arc,
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

#[cfg(target_os = "macos")]
pub(in crate::builtin_execution) mod apple;
#[cfg(not(target_os = "macos"))]
#[path = "local/apple_stub.rs"]
pub(in crate::builtin_execution) mod apple;

const LIMIT: u64 = 25_000_000;

/// Host-owned fixed invocation. Workflow input is only supplied on stdin.
#[derive(Clone, Debug)]
pub struct CommandTtsConfig {
    pub program: PathBuf,
    pub arguments: Vec<String>,
    pub format: String,
}
/// Enable Apple's system speech synthesizer.
#[derive(Clone, Debug)]
pub struct AppleTtsConfig;

#[derive(Clone)]
pub(in crate::builtin_execution) struct Ports {
    pub runner: Arc<dyn ProcessRunner>,
    pub pool: Arc<AdmissionPool>,
    pub lifecycle: Arc<CommandLifecycle>,
    #[cfg(target_os = "macos")]
    pub apple: Option<apple::AppleSay>,
    pub command_executable: Option<Arc<std::os::fd::OwnedFd>>,
}
fn invalid() -> AdapterError {
    AdapterError("local text-to-speech failed".into())
}

impl CommandTtsConfig {
    pub(super) fn valid(&self) -> bool {
        self.program.is_absolute()
            && self.program.canonicalize().ok().as_ref() == Some(&self.program)
            && self.program.is_file()
            && self.arguments.len() <= 64
            && self
                .arguments
                .iter()
                .all(|a| a.len() <= 4096 && !a.contains('\0'))
            && ["wav", "mp3", "flac", "opus", "aac"].contains(&self.format.as_str())
    }
}

pub(super) async fn synthesize(
    command: Option<&CommandTtsConfig>,
    text: &str,
    voice: Option<&str>,
    root: Arc<noko_fsafe::Root>,
    ports: &Ports,
    timeout: Duration,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, AdapterError> {
    let Some(command) = command else {
        return apple::synthesize(text, voice, root, ports, timeout, cancel).await;
    };
    let executable = ports.command_executable.as_ref().ok_or_else(invalid)?;
    let mut spec = CommandSpec::new("/dev/fd/3");
    spec.args.clone_from(&command.arguments);
    #[cfg(unix)]
    spec.extra_files
        .push(executable.try_clone().map_err(|_| invalid())?);
    spec.inherit_env = false;
    spec.stdin = Some(text.as_bytes().to_vec());
    spec.termination = TerminationProfile::KillGroupAlways;
    spec.stdout_limit = Some(LIMIT + 1);
    spec.stderr_limit = Some(0);
    spec.output_limit = Some(LIMIT + 1);
    spec.deadline = SystemTime::now().checked_add(timeout).map(Into::into);
    let report = run_admitted_with_custody(AdmittedExecution {
        lifecycle: &ports.lifecycle,
        pool: &ports.pool,
        runner: &ports.runner,
        weight: 1,
        deadline: tokio::time::Instant::now() + timeout,
        spec,
        cancel,
        custody: None,
    })
    .await?;
    if cancel.is_cancelled() {
        return Err(invalid());
    }
    let output = report.result.map_err(|_| invalid())?;
    if output.exit_code != 0
        || output.signaled
        || output.truncated
        || output.survivors != 0
        || output.stdout.len() as u64 > LIMIT
    {
        return Err(invalid());
    }
    Ok(output.stdout)
}

#[cfg(unix)]
pub(in crate::builtin_execution) fn pin_program(
    path: &std::path::Path,
) -> Result<(Arc<std::os::fd::OwnedFd>, noko_fsafe::Identity), AdapterError> {
    if path.canonicalize().ok().as_deref() != Some(path) {
        return Err(invalid());
    }
    let parent = path.parent().ok_or_else(invalid)?;
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(invalid)?;
    let root = noko_fsafe::Root::open(parent, true, None).map_err(|_| invalid())?;
    let (fd, identity) = root
        .open_executable_descriptor(name)
        .map_err(|_| invalid())?;
    Ok((Arc::new(fd), identity))
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use noko_procrun::{ProcessReport, ProcrunError, RunResult, ShutdownProof};
    use std::{future::Future, pin::Pin};
    struct CommandFake;
    impl ProcessRunner for CommandFake {
        fn run<'a>(
            &'a self,
            _: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            unreachable!()
        }
        fn run_with_shutdown<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
            Box::pin(async move {
                assert_eq!(spec.path, std::path::Path::new("/dev/fd/3"));
                assert_eq!(spec.args, ["fixed"]);
                assert_eq!(spec.extra_files.len(), 1);
                assert!(!spec.inherit_env);
                assert_eq!(spec.stdin.as_deref(), Some(b"synthetic".as_slice()));
                ProcessReport {
                    result: Ok(RunResult {
                        stdout: b"generated".to_vec(),
                        ..Default::default()
                    }),
                    shutdown: ShutdownProof::ConfirmedStopped,
                    owner: None,
                }
            })
        }
    }
    #[tokio::test]
    async fn synthetic_command_transport() {
        let temp = tempfile::tempdir().unwrap();
        let root = Arc::new(
            noko_fsafe::Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap(),
        );
        let (fd, _) = pin_program(std::path::Path::new("/usr/bin/true")).unwrap();
        let ports = Ports {
            runner: Arc::new(CommandFake),
            pool: Arc::new(
                AdmissionPool::new(
                    &temp.path().join("pool"),
                    1,
                    Duration::from_secs(5),
                    Duration::ZERO,
                )
                .unwrap(),
            ),
            lifecycle: Arc::new(CommandLifecycle::default()),
            #[cfg(target_os = "macos")]
            apple: None,
            command_executable: Some(fd),
        };
        let command = CommandTtsConfig {
            program: "/usr/bin/true".into(),
            arguments: vec!["fixed".into()],
            format: "wav".into(),
        };
        assert_eq!(
            synthesize(
                Some(&command),
                "synthetic",
                None,
                root,
                &ports,
                Duration::from_secs(2),
                &CancellationToken::new()
            )
            .await
            .unwrap(),
            b"generated"
        );
        assert!(ports.lifecycle.teardown_verified());
    }
    #[cfg(not(target_os = "macos"))]
    #[tokio::test]
    async fn apple_is_unavailable() {
        assert!(apple::AppleSay::admit().is_err());
        let temp = tempfile::tempdir().unwrap();
        let root = Arc::new(
            noko_fsafe::Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap(),
        );
        let ports = Ports {
            runner: Arc::new(CommandFake),
            pool: Arc::new(
                AdmissionPool::new(
                    &temp.path().join("pool"),
                    1,
                    Duration::from_secs(5),
                    Duration::ZERO,
                )
                .unwrap(),
            ),
            lifecycle: Arc::new(CommandLifecycle::default()),
            command_executable: None,
        };
        assert!(
            synthesize(
                None,
                "synthetic",
                None,
                root,
                &ports,
                Duration::from_secs(2),
                &CancellationToken::new()
            )
            .await
            .is_err()
        );
    }
}
