//! Framing and guest admission for the isolated workflow node worker.

mod guest;
mod privacy;
#[cfg(all(test, unix))]
mod tests;
mod wire;

use std::{
    io::{Read, Write},
    time::{Duration, SystemTime},
};

use noko_procrun::{CommandSpec, RunResult};
use serde::Serialize;
use serde_json::{Map, Value};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

pub use guest::WorkerGuestHome;
use wire::{PRIVATE_REJECTION, RecordFrame, decode_record, private_metadata, private_routing};
pub use wire::{
    WORKER_RECORD_VERSION, WORKER_REQUEST_VERSION, WorkerCapability, WorkerCredential, WorkerEvent,
    WorkerExecutionIdentity, WorkerFailure, WorkerFailureCode, WorkerInput, WorkerMcpServer,
    WorkerNode, WorkerOutput, WorkerOutputContract, WorkerRecord, WorkerRequest, WorkerSessionMode,
    WorkerSessionPolicy, WorkerUsage,
};

/// Maximum UTF-8 bytes per JSON record, excluding the LF delimiter.
pub const MAX_WORKER_RECORD_BYTES: usize = 64 * 1024 * 1024;
const MAX_CAPTURE_BYTES: u64 = 128 * 1024 * 1024;
const ADAPTER_TEARDOWN_BUDGET: Duration = Duration::from_secs(1);
/// The guest refused its HOME or isolation invariants.
pub const WORKER_GUEST_REFUSAL_EXIT: i32 = 112;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WorkerCommandName {
    Noko,
    Riela,
}

impl WorkerCommandName {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Noko => "__noko-node-worker",
            Self::Riela => "__riela-node-worker",
        }
    }
}

impl TryFrom<&str> for WorkerCommandName {
    type Error = WorkerError;
    fn try_from(value: &str) -> Result<Self, Self::Error> {
        match value {
            "__noko-node-worker" => Ok(Self::Noko),
            "__riela-node-worker" => Ok(Self::Riela),
            _ => Err(WorkerError::InvalidRequest),
        }
    }
}

/// Static diagnostics never interpolate request, output, or credential data.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum WorkerError {
    #[error("isolated node worker request is invalid")]
    InvalidRequest,
    #[error("isolated node worker request version is unsupported")]
    UnsupportedRequestVersion,
    #[error("isolated node worker record is invalid")]
    InvalidRecord,
    #[error("isolated node worker record version is unsupported")]
    UnsupportedRecordVersion,
    #[error("isolated node worker record exceeds the size limit")]
    RecordTooLarge,
    #[error("isolated node worker did not send a terminal record")]
    MissingTerminal,
    #[error("isolated node worker refused the guest HOME or isolation policy")]
    GuestRefused,
    #[error("isolated node worker process exited with status {0}")]
    ProcessExit(i32),
    #[error("isolated node worker was cancelled")]
    Cancelled,
    #[error("isolated node worker transport failed")]
    Transport,
}

impl WorkerError {
    /// Map a guest failure to its process exit status.
    pub const fn exit_code(self) -> i32 {
        match self {
            Self::GuestRefused => WORKER_GUEST_REFUSAL_EXIT,
            Self::Cancelled => 130,
            Self::ProcessExit(code) => code,
            _ => 1,
        }
    }
}

/// Read one bounded v4 JSON request followed by EOF.
pub fn read_worker_request(input: impl Read) -> Result<WorkerRequest, WorkerError> {
    let mut bytes = Zeroizing::new(Vec::new());
    input
        .take(MAX_WORKER_RECORD_BYTES as u64 + 2)
        .read_to_end(&mut bytes)
        .map_err(|_| WorkerError::Transport)?;
    let bytes = bytes.strip_suffix(b"\n").unwrap_or(&bytes);
    if bytes.len() > MAX_WORKER_RECORD_BYTES {
        return Err(WorkerError::RecordTooLarge);
    }
    if bytes.contains(&b'\n') {
        return Err(WorkerError::InvalidRequest);
    }
    let request: WorkerRequest =
        serde_json::from_slice(bytes).map_err(|_| WorkerError::InvalidRequest)?;
    request.validate()?;
    Ok(request)
}

/// Encode one v4 request ready for the configured sandbox process stdin.
pub fn encode_worker_request(request: &WorkerRequest) -> Result<Vec<u8>, WorkerError> {
    request.validate()?;
    encode_frame(request, WorkerError::InvalidRequest)
}

/// Build the worker's stdin and one exact hidden subcommand. It returns an
/// argv-only inner CommandSpec for the selected confinement backend.
pub fn prepare_worker_command(
    mut command: CommandSpec,
    name: WorkerCommandName,
    request: &WorkerRequest,
) -> Result<CommandSpec, WorkerError> {
    if !command.path.is_absolute() || !command.args.is_empty() || command.stdin.is_some() {
        return Err(WorkerError::InvalidRequest);
    }
    command.args.push(name.as_str().into());
    command.stdin = Some(encode_worker_request(request)?);
    command.inherit_env = false;
    command.output_limit = Some(
        command
            .output_limit
            .map_or(MAX_CAPTURE_BYTES, |limit| limit.min(MAX_CAPTURE_BYTES)),
    );
    command.on_line = None;
    command.on_chunk = None;
    if let Some(deadline) = request.deadline_time()? {
        let deadline = deadline.into();
        command.deadline = Some(
            command
                .deadline
                .map_or(deadline, |previous| previous.min(deadline)),
        );
    }
    command
        .validate()
        .map_err(|_| WorkerError::InvalidRequest)?;
    Ok(command)
}

/// A valid stream contains zero or more events and exactly one terminal record.
pub struct WorkerResponse {
    pub events: Vec<Box<WorkerEvent>>,
    pub terminal: WorkerRecord,
}

/// Collect one worker process output, interpreting refusal 112 before any
/// stdout and treating truncated capture as invalid.
pub fn collect_worker_output(
    result: &RunResult,
    private: bool,
) -> Result<WorkerResponse, WorkerError> {
    if result.exit_code == WORKER_GUEST_REFUSAL_EXIT && !result.signaled {
        return Err(WorkerError::GuestRefused);
    }
    if result.exit_code != 0 || result.signaled {
        return Err(WorkerError::ProcessExit(result.exit_code));
    }
    if result.truncated
        || result.stdout_invalid_utf8
        || result.stdout.len() as u64 > MAX_CAPTURE_BYTES
        || result.stderr.len() as u64 > MAX_CAPTURE_BYTES
    {
        return Err(WorkerError::InvalidRecord);
    }
    let bytes = result.stdout.strip_suffix(b"\n").unwrap_or(&result.stdout);
    if bytes.is_empty() {
        return Err(WorkerError::MissingTerminal);
    }
    let mut events = Vec::new();
    let mut terminal = None;
    for line in bytes.split(|byte| *byte == b'\n') {
        if terminal.is_some() {
            return Err(WorkerError::InvalidRecord);
        }
        match decode_record(line, private)? {
            WorkerRecord::Event { event } => events.push(event),
            record => terminal = Some(record),
        }
    }
    Ok(WorkerResponse {
        events,
        terminal: terminal.ok_or(WorkerError::MissingTerminal)?,
    })
}

/// Serve one request inside the selected guest. The supplied output validator
/// is the trusted adapter's schema validator. No private payload is emitted
/// without its approval. The selected adapter owns concrete provider dispatch.
pub async fn serve_node_worker(
    guest: &WorkerGuestHome,
    input: impl Read,
    output: impl Write,
    cancel: CancellationToken,
    execute: impl AsyncFnOnce(WorkerRequest, CancellationToken) -> WorkerResponse,
    validate_private_output: impl FnOnce(&Value, &Map<String, Value>) -> bool,
) -> Result<(), WorkerError> {
    guest.require_current()?;
    if cancel.is_cancelled() {
        return Err(WorkerError::Cancelled);
    }
    let mut request = read_worker_request(input)?;
    let private = request.is_ephemeral();
    let schema = private
        .then(|| request.input.node.output.as_ref()?.json_schema.clone())
        .flatten();
    let deadline = request.deadline_time()?;
    if deadline.is_some_and(|deadline| deadline <= SystemTime::now()) {
        return write_response(output, timeout(private), private);
    }
    let timer = deadline
        .map(|deadline| {
            tokio::time::Instant::now()
                .checked_add(
                    deadline
                        .duration_since(SystemTime::now())
                        .unwrap_or_default(),
                )
                .ok_or(WorkerError::InvalidRequest)
        })
        .transpose()?;
    let credentials = request.credentials.take().unwrap_or_default();
    guest.install_credentials(&credentials)?;
    if cancel.is_cancelled() {
        return Err(WorkerError::Cancelled);
    }
    let wait_deadline = async {
        if let Some(timer) = timer {
            tokio::time::sleep_until(timer).await;
        } else {
            std::future::pending::<()>().await;
        }
    };
    let adapter_cancel = cancel.child_token();
    let execution = execute(request, adapter_cancel.clone());
    tokio::pin!(execution);
    let mut response = tokio::select! {
        biased;
        () = cancel.cancelled() => {
            adapter_cancel.cancel();
            let _ = tokio::time::timeout(ADAPTER_TEARDOWN_BUDGET, &mut execution).await;
            return Err(WorkerError::Cancelled);
        }
        () = wait_deadline => {
            adapter_cancel.cancel();
            let _ = tokio::time::timeout(ADAPTER_TEARDOWN_BUDGET, &mut execution).await;
            timeout(private)
        }
        response = &mut execution => response,
    };
    if private {
        response.events.clear();
        sanitize_private_terminal(
            &mut response.terminal,
            schema.as_ref(),
            &credentials,
            validate_private_output,
        );
    }
    drop(credentials);
    write_response(output, response, private)
}

fn timeout(private: bool) -> WorkerResponse {
    let message = if private {
        "ephemeral agent execution failed"
    } else {
        "isolated node worker deadline elapsed"
    };
    WorkerResponse {
        events: vec![],
        terminal: WorkerRecord::Failure {
            failure: WorkerFailure::fixed(WorkerFailureCode::Timeout, message),
            vendor_session_id: None,
        },
    }
}

fn sanitize_private_terminal(
    terminal: &mut WorkerRecord,
    schema: Option<&Value>,
    credentials: &[WorkerCredential],
    validate: impl FnOnce(&Value, &Map<String, Value>) -> bool,
) {
    match terminal {
        WorkerRecord::Result {
            output,
            vendor_session_id,
        } if output.completion_passed && private_routing(&output.when) => {
            *vendor_session_id = None;
            output.prompt_text.clear();
            if !private_metadata(&output.provider) {
                output.provider = "unreported".into();
            }
            if !private_metadata(&output.model) {
                output.model = "unreported".into();
            }
            if let Some(usage) = &mut output.usage {
                usage.provider_raw.clear();
            }
            if privacy::credential_free(output, credentials)
                && schema.is_some_and(|schema| validate(schema, &output.payload))
            {
                return;
            }
        }
        WorkerRecord::Failure {
            failure,
            vendor_session_id,
        } => {
            *vendor_session_id = None;
            failure.message = "ephemeral agent execution failed".into();
            return;
        }
        _ => {}
    }
    *terminal = WorkerRecord::Rejected {
        rejection: PRIVATE_REJECTION.into(),
        vendor_session_id: None,
    };
}

fn write_response(
    mut output: impl Write,
    response: WorkerResponse,
    private: bool,
) -> Result<(), WorkerError> {
    if response.terminal.is_event() {
        return Err(WorkerError::InvalidRecord);
    }
    // Validate the terminal before publishing any events.
    response.terminal.validate(private)?;
    let terminal = encode_record(&response.terminal)?;
    let mut remaining = MAX_CAPTURE_BYTES - terminal.len() as u64;
    for event in response.events {
        let event = WorkerRecord::Event { event };
        event.validate(private)?;
        let bytes = encode_record(&event)?;
        remaining = remaining
            .checked_sub(bytes.len() as u64)
            .ok_or(WorkerError::RecordTooLarge)?;
        output
            .write_all(&bytes)
            .map_err(|_| WorkerError::Transport)?;
    }
    output
        .write_all(&terminal)
        .and_then(|()| output.flush())
        .map_err(|_| WorkerError::Transport)
}

fn encode_record(record: &WorkerRecord) -> Result<Vec<u8>, WorkerError> {
    encode_frame(
        &RecordFrame {
            version: WORKER_RECORD_VERSION,
            record,
        },
        WorkerError::InvalidRecord,
    )
}

fn encode_frame(value: &impl Serialize, invalid: WorkerError) -> Result<Vec<u8>, WorkerError> {
    let mut buffer = BoundedFrame {
        bytes: Zeroizing::new(Vec::new()),
        exceeded: false,
    };
    if serde_json::to_writer(&mut buffer, value).is_err() {
        return Err(if buffer.exceeded {
            WorkerError::RecordTooLarge
        } else {
            invalid
        });
    }
    buffer.bytes.push(b'\n');
    Ok(std::mem::take(&mut *buffer.bytes))
}

struct BoundedFrame {
    bytes: Zeroizing<Vec<u8>>,
    exceeded: bool,
}

impl Write for BoundedFrame {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        if bytes.len() > MAX_WORKER_RECORD_BYTES - self.bytes.len() {
            self.exceeded = true;
            return Err(std::io::ErrorKind::InvalidData.into());
        }
        self.bytes.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}
