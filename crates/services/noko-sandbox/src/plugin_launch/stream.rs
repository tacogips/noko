//! Streaming output framing for prepared plugin launches.
use super::{PreparedPluginLaunch, inject_environment};
use crate::granted_environment_name_allowed;
use noko_procrun::{OutputCallback, ProcessRunner, ProcrunError, StreamKind};
use std::{
    collections::BTreeSet,
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;
use zeroize::{Zeroize, Zeroizing};

/// Receives each complete, redacted line; false requests termination.
pub type PluginLineSink = Arc<dyn Fn(&[u8]) -> bool + Send + Sync>;
/// Output limits and recipient for one invocation.
pub struct PluginStreamOutput {
    pub sink: PluginLineSink,
    pub max_line_bytes: usize,
}
/// Outcome of framing output.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamFraming {
    Clean,
    SinkStopped,
    LineCapExceeded,
}
/// Process status and streaming statistics.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StreamRunResult {
    pub exit_code: i32,
    pub signaled: bool,
    pub delivered_lines: u64,
    pub discarded_oversized_lines: u64,
    pub unterminated_tail: bool,
    pub sink_stopped: bool,
}

#[derive(Default)]
pub(super) struct State {
    pub(super) pending: Zeroizing<Vec<u8>>,
    pub(super) oversized: bool,
    pub(super) delivered_lines: u64,
    pub(super) discarded_oversized_lines: u64,
    pub(super) sink_stopped: bool,
}

// Grow explicitly so the old allocation is wiped before it is released.
fn append_sensitive(buffer: &mut Zeroizing<Vec<u8>>, bytes: &[u8]) {
    let required = buffer.len() + bytes.len();
    if required > buffer.capacity() {
        let capacity = required.max(buffer.capacity().saturating_mul(2));
        let mut replacement = Zeroizing::new(Vec::with_capacity(capacity));
        replacement.extend_from_slice(buffer);
        buffer.zeroize();
        *buffer = replacement;
    }
    buffer.extend_from_slice(bytes);
}

pub(super) fn framer(
    output: PluginStreamOutput,
    secrets: Vec<Zeroizing<Vec<u8>>>,
    cancel: CancellationToken,
) -> (Arc<Mutex<State>>, OutputCallback) {
    let state = Arc::new(Mutex::new(State::default()));
    let shared = state.clone();
    let callback = Arc::new(move |kind, bytes: &[u8]| {
        if kind != StreamKind::Stdout {
            return;
        }
        let mut state = shared.lock().unwrap_or_else(|e| e.into_inner());
        if state.sink_stopped {
            return;
        }
        for &byte in bytes {
            if byte == b'\n' {
                if state.oversized {
                    state.oversized = false;
                    continue;
                }
                let mut redacted = Zeroizing::new(Vec::new());
                let mut i = 0;
                while i < state.pending.len() {
                    if let Some(secret) = secrets
                        .iter()
                        .filter(|s| !s.is_empty() && state.pending[i..].starts_with(s.as_slice()))
                        .max_by_key(|s| s.len())
                    {
                        append_sensitive(&mut redacted, b"[REDACTED]");
                        i += secret.len();
                    } else {
                        append_sensitive(&mut redacted, &state.pending[i..i + 1]);
                        i += 1;
                    }
                }
                state.pending.zeroize();
                state.delivered_lines += 1;
                if !(output.sink)(&redacted) {
                    state.sink_stopped = true;
                    cancel.cancel();
                    return;
                }
            } else if !state.oversized {
                if state.pending.len() == output.max_line_bytes {
                    state.pending.zeroize();
                    state.oversized = true;
                    state.discarded_oversized_lines += 1;
                } else {
                    append_sensitive(&mut state.pending, &[byte]);
                }
            }
        }
    });
    (state, callback)
}

pub(super) fn inject_grants(
    command: &mut noko_procrun::CommandSpec,
    grants: &[(String, Zeroizing<String>)],
) -> Result<(), ProcrunError> {
    let invalid = || ProcrunError::InvalidCommand("invalid prepared plugin environment".into());
    let mut names = BTreeSet::new();
    if grants.len() > 32 {
        return Err(invalid());
    }
    for (name, value) in grants {
        if !granted_environment_name_allowed(name)
            || !names.insert(name)
            || command.env.iter().any(|(key, _)| key == name)
            || value.len() > 64 * 1024
            || value
                .bytes()
                .any(|byte| matches!(byte, b'\0' | b'\n' | b'\r'))
        {
            return Err(invalid());
        }
    }
    command.env.extend(
        grants
            .iter()
            .map(|(name, value)| (name.clone(), value.to_string())),
    );
    Ok(())
}

impl PreparedPluginLaunch {
    /// Run a prepared invocation and deliver bounded, redacted stdout lines.
    pub async fn run_streaming_with_plugin_environment(
        mut self,
        host_env: Vec<(String, String)>,
        granted_env: Vec<(String, Zeroizing<String>)>,
        bearer: &str,
        output: PluginStreamOutput,
        runner: &dyn ProcessRunner,
        cancel: CancellationToken,
    ) -> Result<StreamRunResult, ProcrunError> {
        if cancel.is_cancelled() {
            return Err(ProcrunError::Cancelled);
        }
        self.recheck()?;
        inject_environment(&mut self.command, host_env, bearer, self.allow_api_url)?;
        inject_grants(&mut self.command, &granted_env)?;
        if !(1..=16 * 1024 * 1024).contains(&output.max_line_bytes) {
            return Err(ProcrunError::InvalidCommand(
                "invalid prepared plugin environment".into(),
            ));
        }
        let mut secrets = vec![Zeroizing::new(bearer.as_bytes().to_vec())];
        secrets.extend(
            granted_env
                .iter()
                .filter(|(_, value)| value.len() >= 8)
                .map(|(_, value)| Zeroizing::new(value.as_bytes().to_vec())),
        );
        let child = cancel.child_token();
        let (state, callback) = framer(output, secrets, child.clone());
        self.command.stdout_limit = Some(0);
        self.command.stderr_limit = Some(0);
        self.command.output_limit = None;
        self.command.on_line = None;
        self.command.on_chunk = Some(callback);
        let result = runner.run(self.command, child).await;
        let state = state.lock().unwrap_or_else(|e| e.into_inner());
        if cancel.is_cancelled() && !state.sink_stopped {
            return Err(ProcrunError::Cancelled);
        }
        let (exit_code, signaled) = match result {
            Ok(result) => (result.exit_code, result.signaled),
            Err(ProcrunError::Cancelled) if state.sink_stopped => (-1, true),
            Err(error) => return Err(error),
        };
        Ok(StreamRunResult {
            exit_code,
            signaled,
            delivered_lines: state.delivered_lines,
            discarded_oversized_lines: state.discarded_oversized_lines,
            unterminated_tail: !state.pending.is_empty() || state.oversized,
            sink_stopped: state.sink_stopped,
        })
    }
}
