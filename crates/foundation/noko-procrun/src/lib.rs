//! Bounded, argv-only subprocess execution.
mod command;
mod error;
mod interactive;
#[cfg(unix)]
mod proctree;
#[cfg(not(unix))]
mod runner_other;
#[cfg(unix)]
mod runner_unix;

pub use command::{CommandSpec, RunResult, StreamKind, TerminationProfile};
pub use error::ProcrunError;
pub use interactive::InteractiveChild;
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

/// Object-safe interface for running a process.
pub trait ProcessRunner: Send + Sync {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>>;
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
}
impl SystemProcessRunner {
    /// Starts an interactive process.
    pub fn spawn_interactive(&self, spec: CommandSpec) -> Result<InteractiveChild, ProcrunError> {
        InteractiveChild::spawn(spec)
    }
}
