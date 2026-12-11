//! Bounded, argv-only subprocess execution.
mod command;
mod error;
mod interactive;
#[cfg(unix)]
mod lines;
#[cfg(unix)]
mod proctree;
#[cfg(not(unix))]
mod runner_other;
#[cfg(unix)]
mod runner_unix;

pub use command::{CommandSpec, OutputCallback, RunResult, StreamKind, TerminationProfile};
pub use error::ProcrunError;
pub use interactive::InteractiveChild;
#[cfg(unix)]
pub use lines::MAX_LINE_BYTES;
use std::{future::Future, pin::Pin, sync::Arc};
use tokio_util::sync::CancellationToken;

/// Evidence about the lifetime of a process tree after execution.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShutdownProof {
    /// No process was launched.
    NeverStarted,
    /// The process tree was observed to have stopped.
    ConfirmedStopped,
    /// Shutdown could not be proved.
    Unverified,
}

/// A spawned process whose shutdown could not be proved. The host must retain
/// this owner while its lifecycle is unresolved.
#[derive(Debug, Clone)]
pub struct UnverifiedProcess {
    child: Arc<tokio::sync::Mutex<tokio::process::Child>>,
    process_group: Option<u32>,
}

impl UnverifiedProcess {
    /// Process group identity captured immediately after spawn.
    #[must_use]
    pub fn process_group(&self) -> Option<u32> {
        self.process_group
    }

    /// Whether the child handle still has a live process identity.
    #[must_use]
    pub fn child_id(&self) -> Option<u32> {
        self.child.try_lock().ok().and_then(|child| child.id())
    }

    /// Stop the owned live process group and verify its disappearance.
    #[cfg(unix)]
    pub async fn stop_and_wait(&self) -> Result<(), ProcrunError> {
        runner_unix::stop_owner(self).await
    }

    /// Whether two handles own the same spawned child.
    #[must_use]
    pub fn same_process(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.child, &other.child)
    }
}

/// Shared ownership of descriptors needed by an external process lifecycle.
#[cfg(unix)]
#[derive(Debug, Clone)]
pub struct ProcessResources(Arc<ResourceContents>);

#[cfg(unix)]
#[derive(Debug)]
struct ResourceContents {
    files: Vec<std::os::fd::OwnedFd>,
    identity: Option<String>,
}

#[cfg(unix)]
impl ProcessResources {
    #[must_use]
    pub fn new(files: Vec<std::os::fd::OwnedFd>) -> Self {
        Self(Arc::new(ResourceContents {
            files,
            identity: None,
        }))
    }
    /// Bind an external lifecycle identity to its descriptors.
    #[must_use]
    pub fn named(files: Vec<std::os::fd::OwnedFd>, identity: String) -> Self {
        Self(Arc::new(ResourceContents {
            files,
            identity: Some(identity),
        }))
    }
    #[must_use]
    pub fn descriptors(&self) -> &[std::os::fd::OwnedFd] {
        &self.0.files
    }
    #[must_use]
    pub fn identity(&self) -> Option<&str> {
        self.0.identity.as_deref()
    }
    #[must_use]
    pub fn same_resources(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }
}

/// Process result together with independently established shutdown evidence.
#[derive(Debug)]
pub struct ProcessReport {
    pub result: Result<RunResult, ProcrunError>,
    pub shutdown: ShutdownProof,
    pub owner: Option<UnverifiedProcess>,
}

/// Object-safe interface for running a process.
pub trait ProcessRunner: Send + Sync {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>>;

    /// Publish descriptors that must survive until an external lifecycle stops.
    #[cfg(unix)]
    fn retain_resources(&self, _resources: ProcessResources) {}

    /// Release previously published descriptors after shutdown was confirmed.
    #[cfg(unix)]
    fn release_resources(&self, _resources: &ProcessResources) {}

    /// Runs with shutdown evidence. Implementations that do not provide proof fail closed.
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            ProcessReport {
                result: self.run(spec, cancel).await,
                shutdown: ShutdownProof::Unverified,
                owner: None,
            }
        })
    }

    /// Publish process ownership at spawn when supported by the backend.
    ///
    /// Dropping the system runner's future SIGKILLs the child's process group. A
    /// published owner can still reap the leader and verify the group is gone.
    fn run_with_owner<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
        observer: Arc<dyn Fn(UnverifiedProcess) + Send + Sync>,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            let report = self.run_with_shutdown(spec, cancel).await;
            if let Some(owner) = &report.owner {
                observer(owner.clone());
            }
            report
        })
    }
}

/// Runs processes using the operating system.
#[derive(Debug, Clone, Default)]
pub struct SystemProcessRunner;

impl ProcessRunner for SystemProcessRunner {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        #[cfg(unix)]
        {
            Box::pin(runner_unix::run(spec, cancel))
        }
        #[cfg(not(unix))]
        {
            Box::pin(runner_other::run(spec, cancel))
        }
    }

    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        #[cfg(unix)]
        {
            Box::pin(runner_unix::run_with_shutdown(spec, cancel))
        }
        #[cfg(not(unix))]
        {
            Box::pin(async move {
                ProcessReport {
                    result: runner_other::run(spec, cancel).await,
                    shutdown: ShutdownProof::NeverStarted,
                    owner: None,
                }
            })
        }
    }

    fn run_with_owner<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
        observer: Arc<dyn Fn(UnverifiedProcess) + Send + Sync>,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        #[cfg(unix)]
        {
            Box::pin(runner_unix::run_with_owner(spec, cancel, observer))
        }
        #[cfg(not(unix))]
        {
            let _ = observer;
            self.run_with_shutdown(spec, cancel)
        }
    }
}
impl SystemProcessRunner {
    /// Starts an interactive process.
    pub fn spawn_interactive(&self, spec: CommandSpec) -> Result<InteractiveChild, ProcrunError> {
        InteractiveChild::spawn(spec)
    }
}
