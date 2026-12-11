use crate::ProcrunError;
use std::{collections::BTreeMap, path::PathBuf, sync::Arc};

/// The output stream being observed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamKind {
    Stdout,
    Stderr,
}
/// Process cleanup policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TerminationProfile {
    #[default]
    TerminateGroup,
    AwaitOwner,
    KillGroupAlways,
}
/// Output callback.
pub type OutputCallback = Arc<dyn Fn(StreamKind, &[u8]) + Send + Sync>;
/// Parameters for an argv-only child process.
pub struct CommandSpec {
    pub path: PathBuf,
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    pub inherit_env: bool,
    pub unset_env: Vec<String>,
    pub dir: Option<PathBuf>,
    pub stdin: Option<Vec<u8>>,
    /// Optional asynchronous input source, consumed incrementally by the child.
    pub stdin_stream: Option<Box<dyn tokio::io::AsyncRead + Unpin + Send>>,
    #[cfg(unix)]
    pub extra_files: Vec<std::os::fd::OwnedFd>,
    pub termination: TerminationProfile,
    pub deadline: Option<noko_clock::InstantUtc>,
    pub stdout_limit: Option<u64>,
    pub stderr_limit: Option<u64>,
    pub output_limit: Option<u64>,
    /// Receives output line by line, each slice at most `MAX_LINE_BYTES` long and
    /// no longer than this stream's retention cap or the combined output limit.
    pub on_line: Option<OutputCallback>,
    /// Receives raw output, never including bytes past `output_limit`.
    pub on_chunk: Option<OutputCallback>,
}
impl CommandSpec {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self {
            path: path.into(),
            args: vec![],
            env: vec![],
            inherit_env: true,
            unset_env: vec![],
            dir: None,
            stdin: None,
            stdin_stream: None,
            #[cfg(unix)]
            extra_files: vec![],
            termination: TerminationProfile::default(),
            deadline: None,
            stdout_limit: None,
            stderr_limit: None,
            output_limit: None,
            on_line: None,
            on_chunk: None,
        }
    }
    pub fn validate(&self) -> Result<(), ProcrunError> {
        let bad = || ProcrunError::InvalidCommand("invalid path, argument, or environment".into());
        if (self.stdin.is_some() && self.stdin_stream.is_some())
            || !self.path.is_absolute()
            || self.path.as_os_str().as_encoded_bytes().contains(&0)
            || self
                .dir
                .as_ref()
                .is_some_and(|p| p.as_os_str().as_encoded_bytes().contains(&0))
            || self.args.iter().any(|a| a.contains('\0'))
            || self
                .env
                .iter()
                .any(|(k, v)| k.is_empty() || k.contains(['=', '\0']) || v.contains('\0'))
            || self
                .unset_env
                .iter()
                .any(|k| k.is_empty() || k.contains(['=', '\0']))
        {
            return Err(bad());
        }
        Ok(())
    }
    pub fn resolve_env(&self, parent: &[(String, String)]) -> Vec<(String, String)> {
        let mut env = BTreeMap::new();
        if self.inherit_env {
            env.extend(parent.iter().cloned());
        }
        for k in &self.unset_env {
            env.remove(k);
        }
        env.extend(self.env.iter().cloned());
        env.into_iter().collect()
    }
}
/// Captured child output and termination status.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RunResult {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub exit_code: i32,
    pub signaled: bool,
    pub stdout_retained_bytes: u64,
    pub stdout_invalid_utf8: bool,
    pub truncated: bool,
    pub survivors: usize,
}
