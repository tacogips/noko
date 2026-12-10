//! Bounded JSONL processing for confined plugin commands.
use std::sync::{Arc, Mutex};
use std::time::Duration;

use noko_procrun::StreamKind;
use tokio_util::sync::CancellationToken;

use super::{CommandExit, CommandLaunchOptions, PluginLaunchError, PluginLauncher};
use crate::resolution::ResolvedCommand;

/// Callback receiving a validated JSONL record; false requests cancellation.
pub type JsonlLineSink = Arc<dyn Fn(&[u8]) -> bool + Send + Sync>;

/// Controls the bounds and sink for one confined JSONL command invocation.
pub struct JsonlStreamOptions<'a> {
    pub arguments: &'a [String],
    pub timeout: Duration,
    pub max_line_bytes: usize,
    pub max_total_bytes: usize,
    /// Return false to stop the invocation when the consumer cannot accept a record.
    pub on_line: JsonlLineSink,
}

#[derive(Default)]
struct State {
    pending: Vec<u8>,
    total: usize,
    failed: bool,
}

impl PluginLauncher<'_> {
    /// Stream bounded, newline-terminated JSON records until exit or cancellation.
    /// The caller may restart on a returned exit or error, with its own backoff policy.
    pub async fn run_cli_command_jsonl(
        &self,
        command: &ResolvedCommand,
        options: JsonlStreamOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<CommandExit, PluginLaunchError> {
        if options.max_line_bytes == 0 || options.max_total_bytes == 0 {
            return Err(PluginLaunchError::InvalidInput);
        }
        let state = Arc::new(Mutex::new(State::default()));
        let child_cancel = cancel.child_token();
        let callback = {
            let state = state.clone();
            let stop = child_cancel.clone();
            let on_line = options.on_line;
            let line_limit = options.max_line_bytes;
            let total_limit = options.max_total_bytes;
            Arc::new(move |kind, bytes: &[u8]| {
                if kind != StreamKind::Stdout {
                    return;
                }
                let Ok(mut state) = state.lock() else {
                    stop.cancel();
                    return;
                };
                if state.failed {
                    return;
                }
                state.total = state.total.saturating_add(bytes.len());
                if state.total > total_limit {
                    state.failed = true;
                    stop.cancel();
                    return;
                }
                for byte in bytes {
                    if *byte == b'\n' {
                        if serde_json::from_slice::<serde_json::Value>(&state.pending).is_err()
                            || !on_line(&state.pending)
                        {
                            state.failed = true;
                            stop.cancel();
                            return;
                        }
                        state.pending.clear();
                    } else if state.pending.len() >= line_limit {
                        state.failed = true;
                        stop.cancel();
                        return;
                    } else {
                        state.pending.push(*byte);
                    }
                }
            })
        };
        let result = self
            .run_cli_command(
                command,
                CommandLaunchOptions {
                    arguments: options.arguments,
                    timeout: options.timeout,
                    stdin: Vec::new(),
                    stdin_stream: None,
                    output: Some(callback),
                    cwd: None,
                },
                child_cancel,
            )
            .await;
        let state = state.lock().map_err(|_| PluginLaunchError::ProcessFailed)?;
        if cancel.is_cancelled() {
            return Err(PluginLaunchError::Cancelled);
        }
        if state.failed {
            return Err(PluginLaunchError::InvalidInput);
        }
        if result.is_ok() && !state.pending.is_empty() {
            return Err(PluginLaunchError::InvalidInput);
        }
        result
    }
}
