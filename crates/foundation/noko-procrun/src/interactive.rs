use crate::{CommandSpec, ProcrunError};
use std::{process::ExitStatus, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStderr, ChildStdout},
};

/// A running interactive process, killed on drop.
pub struct InteractiveChild {
    child: Child,
    stdout: Option<BufReader<ChildStdout>>,
    #[cfg(unix)]
    pid: Option<rustix::process::Pid>,
}
impl InteractiveChild {
    #[cfg(unix)]
    pub(crate) fn spawn(spec: CommandSpec) -> Result<Self, ProcrunError> {
        let mut child = crate::runner_unix::spawn(&spec)?;
        let pid =
            rustix::process::Pid::from_raw(child.id().ok_or(ProcrunError::OwnershipLost)? as i32)
                .ok_or(ProcrunError::OwnershipLost)?;
        let stdout = child.stdout.take().map(BufReader::new);
        Ok(Self {
            child,
            stdout,
            pid: Some(pid),
        })
    }
    #[cfg(not(unix))]
    pub(crate) fn spawn(_spec: CommandSpec) -> Result<Self, ProcrunError> {
        Err(ProcrunError::Unsupported)
    }
    /// Return the directly owned child PID while the child has not been reaped.
    /// A PID alone is not a persistent process identity.
    #[cfg(target_os = "linux")]
    pub fn live_child_id(&self) -> Option<u32> {
        self.child.id()
    }
    pub async fn write_stdin(&mut self, data: &[u8]) -> Result<(), ProcrunError> {
        self.child
            .stdin
            .as_mut()
            .ok_or(ProcrunError::OwnershipLost)?
            .write_all(data)
            .await
            .map_err(ProcrunError::Io)
    }
    pub fn close_stdin(&mut self) {
        self.child.stdin.take();
    }
    pub async fn read_stdout_line(&mut self) -> Result<Option<String>, ProcrunError> {
        let mut line = String::new();
        let n = self
            .stdout
            .as_mut()
            .ok_or(ProcrunError::OwnershipLost)?
            .read_line(&mut line)
            .await
            .map_err(ProcrunError::Io)?;
        Ok((n != 0).then_some(line))
    }
    pub fn take_stdout(&mut self) -> Option<BufReader<ChildStdout>> {
        self.stdout.take()
    }
    pub fn take_stderr(&mut self) -> Option<ChildStderr> {
        self.child.stderr.take()
    }
    /// Close input and wait for natural exit and an empty original process group.
    /// The caller supplies its own deadline. This does not attest to detached descendants.
    pub async fn wait_for_exit(&mut self) -> Result<ExitStatus, ProcrunError> {
        self.close_stdin();
        let status = self.child.wait().await.map_err(ProcrunError::Io)?;
        #[cfg(unix)]
        if let Some(pid) = self.pid {
            crate::proctree::barrier(pid).await?;
            self.pid = None;
        }
        Ok(status)
    }

    pub async fn shutdown(&mut self, grace: Duration) -> Result<(), ProcrunError> {
        self.close_stdin();
        #[cfg(unix)]
        {
            let Some(pid) = self.pid else {
                return Ok(());
            };
            crate::proctree::terminate(
                &mut self.child,
                pid,
                crate::TerminationProfile::TerminateGroup,
                grace,
            )
            .await;
            self.child.wait().await.map_err(ProcrunError::Io)?;
            crate::proctree::barrier(pid).await?;
            self.pid = None;
        }
        #[cfg(not(unix))]
        {
            let _ = grace;
            return Err(ProcrunError::Unsupported);
        }
        #[cfg(unix)]
        Ok(())
    }
}
impl Drop for InteractiveChild {
    fn drop(&mut self) {
        #[cfg(unix)]
        if let Some(pid) = self.pid {
            crate::proctree::signal(pid, true, rustix::process::Signal::KILL);
        }
        let _ = self.child.start_kill();
    }
}
