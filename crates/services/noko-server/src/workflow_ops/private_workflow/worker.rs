//! Public worker-side endpoint for the private workflow protocol.
use std::{
    collections::BTreeMap,
    io::Write,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use serde_json::{Map, Value, json};
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio_util::sync::CancellationToken;
use zeroize::{Zeroize, Zeroizing};

use super::{
    plan::{Plan, unique_credentials, validate_environment},
    protocol::{self, APPLE_EPOCH, MAX_RECORD},
};
pub use noko_sandbox::worker::WorkerFailureCode;

/// Read-only workflow plan presented to the executor.
pub struct PrivatePlanView(Plan);
impl PrivatePlanView {
    pub fn workflow_id(&self) -> &str {
        &self.0.workflow_id
    }
    /// Absolute guest path to the workflow definition directory; defaults to `/app/workflows`.
    /// The workflow ID identifies a child directory within this root.
    pub fn definition_root(&self) -> &str {
        &self.0.definition_root
    }
    pub fn entry_step_id(&self) -> Option<&str> {
        self.0.entry_step_id.as_deref()
    }
    pub fn variables(&self) -> &Map<String, Value> {
        &self.0.variables
    }
    pub fn output_schema(&self) -> &Map<String, Value> {
        &self.0.output_schema
    }
    pub fn max_steps(&self) -> Option<u32> {
        self.0.max_steps
    }
    pub fn max_concurrency(&self) -> Option<u32> {
        self.0.max_concurrency
    }
    pub fn timeout_seconds(&self) -> Option<u64> {
        self.0.timeout_seconds
    }
}

/// Validated request for a single private workflow execution.
pub struct PrivateWorkerRequest {
    plan: PrivatePlanView,
    deadline: SystemTime,
    environment: BTreeMap<String, String>,
    capabilities: Vec<(String, String)>,
    credentials: Vec<(String, Zeroizing<String>)>,
}
impl PrivateWorkerRequest {
    pub fn plan(&self) -> &PrivatePlanView {
        &self.plan
    }
    pub fn deadline(&self) -> SystemTime {
        self.deadline
    }
    pub fn environment(&self) -> &BTreeMap<String, String> {
        &self.environment
    }
    pub fn capabilities(&self) -> &[(String, String)] {
        &self.capabilities
    }
    pub fn credentials(&self) -> impl Iterator<Item = (&str, &Zeroizing<String>)> {
        self.credentials
            .iter()
            .map(|(path, value)| (path.as_str(), value))
    }
}

/// Executor result encoded as a private workflow reply.
pub enum PrivateWorkerOutcome {
    Result {
        model: String,
        payload: Map<String, Value>,
    },
    Failure(WorkerFailureCode),
}

/// Errors preventing the worker from completing the protocol.
#[derive(Debug, thiserror::Error)]
pub enum PrivateWorkerError {
    #[error("invalid private worker protocol")]
    Protocol,
    #[error("private worker cancelled")]
    Cancelled,
    #[error("private worker I/O error")]
    Io(#[from] std::io::Error),
    #[error("private worker serialization error")]
    Serialization(#[from] serde_json::Error),
}
impl PrivateWorkerError {
    pub fn exit_code(&self) -> i32 {
        match self {
            Self::Protocol => 2,
            Self::Cancelled => 130,
            _ => 1,
        }
    }
}

/// Read one v3 request, execute it, and write one v3 reply.
pub async fn serve_private_workflow_worker(
    input: impl AsyncRead + Unpin,
    mut output: impl Write,
    cancel: CancellationToken,
    execute: impl AsyncFnOnce(PrivateWorkerRequest, CancellationToken) -> PrivateWorkerOutcome,
) -> Result<(), PrivateWorkerError> {
    let mut bytes = Zeroizing::new(Vec::new());
    let mut bounded_input = input.take((MAX_RECORD + 2) as u64);
    tokio::select! {
        biased;
        _ = cancel.cancelled() => return Err(PrivateWorkerError::Cancelled),
        result = bounded_input.read_to_end(&mut bytes) => { result?; }
    }
    if bytes.len() > MAX_RECORD + 1
        || bytes.last() != Some(&b'\n')
        || bytes[..bytes.len().saturating_sub(1)].contains(&b'\n')
    {
        return Err(PrivateWorkerError::Protocol);
    }
    let wire: protocol::Request =
        serde_json::from_slice(&bytes).map_err(|_| PrivateWorkerError::Protocol)?;
    if wire.version != 3
        || !protocol::valid_capabilities(&wire.capabilities)
        || !wire.deadline.is_finite()
    {
        return Err(PrivateWorkerError::Protocol);
    }
    let epoch = UNIX_EPOCH + Duration::from_secs(APPLE_EPOCH);
    let duration = Duration::try_from_secs_f64(wire.deadline.abs())
        .map_err(|_| PrivateWorkerError::Protocol)?;
    let deadline = if wire.deadline.is_sign_negative() {
        epoch.checked_sub(duration)
    } else {
        epoch.checked_add(duration)
    }
    .ok_or(PrivateWorkerError::Protocol)?;
    // Use the same semantic validation as the host before invoking any executor.
    let plan =
        Plan::parse(serde_json::to_value(&wire.plan).map_err(|_| PrivateWorkerError::Protocol)?)
            .map_err(|_| PrivateWorkerError::Protocol)?;
    let mut credentials: BTreeMap<_, _> = wire
        .credentials
        .iter()
        .map(|c| (c.home_path.clone(), c.value.clone()))
        .collect();
    let valid = credentials.len() == wire.credentials.len()
        && validate_environment(&wire.environment).is_ok()
        && unique_credentials(&credentials, &wire.environment);
    for value in credentials.values_mut() {
        value.zeroize();
    }
    if !valid {
        return Err(PrivateWorkerError::Protocol);
    }
    let expected_model = plan.workflow_id.clone();
    let caps = wire.capabilities.clone();
    let request = PrivateWorkerRequest {
        plan: PrivatePlanView(plan),
        deadline,
        environment: wire.environment,
        capabilities: wire
            .capabilities
            .into_iter()
            .map(|c| (c.backend, c.model))
            .collect(),
        credentials: wire
            .credentials
            .into_iter()
            .map(|mut c| {
                (
                    std::mem::take(&mut c.home_path),
                    Zeroizing::new(std::mem::take(&mut c.value)),
                )
            })
            .collect(),
    };
    let outcome = if deadline <= SystemTime::now() {
        PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout)
    } else {
        let duration = deadline
            .duration_since(SystemTime::now())
            .unwrap_or_default();
        tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(PrivateWorkerError::Cancelled),
            _ = tokio::time::sleep(duration) => PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout),
            result = execute(request, cancel.clone()) => result,
        }
    };
    let mut reply = match outcome {
        PrivateWorkerOutcome::Result { model: _, payload } => {
            let model = expected_model;
            json!({"version":3,"capabilities":caps,"kind":"result","output":{"provider":"noko","model":model,"promptText":"","completionPassed":true,"when":{"always":true},"payload":payload}})
        }
        PrivateWorkerOutcome::Failure(code) => {
            json!({"version":3,"capabilities":caps,"kind":"failure","failure":{"code":code,"message":"ephemeral agent execution failed"}})
        }
    };
    reply.sort_all_objects();
    serde_json::to_writer(&mut output, &reply)?;
    output.write_all(b"\n")?;
    Ok(())
}
