//! Bounded subprocess execution and process-group lifecycle.
mod framer;
mod group;
mod spawn;

pub use framer::{BoundedLineFramer, StderrTail};
pub use group::{exit_code, terminate_process_group};
pub(crate) use spawn::ProcessGroupGuard;
pub use spawn::{run_streaming_lines, spawn_piped_group};

use crate::core::{ChildEnvironment, EnvMap};
use std::{path::PathBuf, time::Duration};

pub const MAX_STREAM_LINE_BYTES: usize = 16 * 1024 * 1024;
pub const STDERR_TAIL_BYTES: usize = 2 * 1024;
pub const READ_CHUNK_BYTES: usize = 16 * 1024;
pub const DEFAULT_KILL_GRACE: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamName {
    Stdout,
    Stderr,
}

#[derive(Debug, thiserror::Error)]
pub enum ProcessError {
    #[error("process spawn failed: {0}")]
    Spawn(String),
    #[error("process cancelled")]
    Cancelled,
    #[error("process timed out")]
    Timeout,
    #[error("{stream:?} line exceeds {limit} bytes")]
    OutputLimitExceeded { stream: StreamName, limit: usize },
    #[error("process exited with code {code}: {stderr_tail}")]
    NonZeroExit { code: i32, stderr_tail: String },
    #[error("process I/O failed: {0}")]
    Io(String),
}

pub struct ProcessRequest {
    pub executable: String,
    pub args: Vec<String>,
    pub cwd: Option<PathBuf>,
    pub env: EnvMap,
    pub extra_env: ChildEnvironment,
    pub stdin: Option<Vec<u8>>,
    pub kill_grace: Duration,
    pub max_stdout_line_bytes: usize,
    pub max_stderr_line_bytes: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExitOutcome {
    pub exit_code: i32,
    pub stderr_tail: String,
}
