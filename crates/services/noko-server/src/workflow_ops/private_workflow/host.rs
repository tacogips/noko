use super::plan::{Plan, unique_credentials, validate_environment};
use crate::workflow_ops::{PrivateBackend, WorkflowOpsGrant};
use noko_plugin::invocation::ScopeSet;
use noko_session::outputschema::{ValidationStatus, ValidatorOptions, validate_output};
use noko_workflow::{
    instance::sandbox::{Backend, Sandbox},
    model::WorkflowId,
};
use serde::Serialize;
use serde_json::Value;
use std::{
    collections::BTreeMap,
    future::Future,
    pin::Pin,
    time::{Duration, Instant},
};

const ID: &str = "noko/private-workflow";
const MAX_RECORD: usize = 64 * 1024 * 1024;
#[derive(Serialize)]
pub(super) struct WorkerRequest {
    pub version: u8,
    pub plan: Plan,
    pub environment: BTreeMap<String, String>,
    pub credentials: BTreeMap<String, String>,
}
#[derive(Debug, Clone, Copy)]
pub(super) enum WorkerFailure {
    Timeout,
    Transport,
    Execution,
    InvalidOutput,
}
pub(super) struct WorkerOutput {
    pub root_output: Value,
    pub provider: String,
    pub model: String,
    pub prompt_text: String,
    pub vendor_session_id: Option<String>,
    pub usage: Option<Value>,
}
pub(super) struct HostOutput {
    pub root_output: Value,
    pub provider: String,
    pub model: String,
}
pub(super) trait PrivateWorkerLauncher: Send + Sync {
    // Implementations must enforce the absolute deadline and keep custody until the worker stops,
    // including cancellation.
    fn launch<'a>(
        &'a self,
        backend: &'a dyn PrivateBackend,
        sandbox: &'a Sandbox,
        request: WorkerRequest,
        deadline: Instant,
    ) -> Pin<Box<dyn Future<Output = Result<WorkerOutput, WorkerFailure>> + Send + 'a>>;
}
pub(super) struct Invocation<'a> {
    pub grant: Option<&'a WorkflowOpsGrant>,
    pub ceiling: &'a ScopeSet,
    pub owner: &'a str,
    pub workflow: &'a WorkflowId,
    pub version: Option<&'a str>,
    pub sandbox: &'a Sandbox,
    pub has_outer_container: bool,
    pub config: Value,
    pub environment: BTreeMap<String, String>,
    pub runtime_environment: &'a BTreeMap<String, String>,
    pub deadline: Option<Instant>,
}
#[derive(Debug, PartialEq, Eq)]
pub(super) enum HostFailure {
    Unauthorized,
    InvalidConfiguration,
    Policy,
    Timeout,
    Transport,
    Execution,
    InvalidOutput,
}
impl HostFailure {
    pub fn message(&self) -> &'static str {
        match self {
            Self::Unauthorized => "workflow operation unauthorized",
            Self::InvalidConfiguration => "invalid private workflow configuration",
            Self::Policy => "private-workflow requires an ephemeral container sandbox",
            Self::Timeout => "private workflow deadline expired",
            Self::Transport => "private workflow transport failed",
            Self::Execution => "private workflow execution failed",
            Self::InvalidOutput => "private workflow output contract rejected",
        }
    }
}
pub(super) async fn execute(
    launcher: &dyn PrivateWorkerLauncher,
    call: Invocation<'_>,
) -> Result<HostOutput, HostFailure> {
    let grant = call.grant.ok_or(HostFailure::Unauthorized)?;
    let policy = grant.private.as_ref().ok_or(HostFailure::Unauthorized)?;
    if call.owner != grant.owner
        || call.workflow != &grant.workflow_id
        || !grant.allowed.contains(ID)
        || !call.ceiling.contains(ID)
    {
        return Err(HostFailure::Unauthorized);
    }
    if call.version.is_some_and(|v| v != "1")
        || call.sandbox.backend != Backend::Container
        || !call.sandbox.ephemeral_home
        || call.has_outer_container
        || call.sandbox.validate().is_err()
    {
        return Err(HostFailure::Policy);
    }
    let plan = Plan::parse(call.config).map_err(|_| HostFailure::InvalidConfiguration)?;
    validate_environment(&call.environment).map_err(|_| HostFailure::InvalidConfiguration)?;
    let mut credentials = BTreeMap::new();
    for (name, target) in &call.sandbox.credential_environment {
        if call.environment.contains_key(name) {
            return Err(HostFailure::InvalidConfiguration);
        }
        let value = call
            .runtime_environment
            .get(name)
            .ok_or(HostFailure::InvalidConfiguration)?;
        credentials.insert(target.clone(), value.clone());
    }
    if !unique_credentials(&credentials, &call.environment) {
        return Err(HostFailure::InvalidConfiguration);
    }
    let now = Instant::now();
    let limit = now
        .checked_add(Duration::from_secs(plan.timeout_seconds.unwrap_or(600)))
        .ok_or(HostFailure::InvalidConfiguration)?;
    let deadline = call.deadline.map_or(limit, |d| d.min(limit));
    if deadline <= now {
        return Err(HostFailure::Timeout);
    }
    let schema = Value::Object(plan.output_schema.clone());
    let model = plan.workflow_id.clone();
    let request = WorkerRequest {
        version: 2,
        plan,
        environment: call.environment,
        credentials,
    };
    if serde_json::to_vec(&request)
        .map_err(|_| HostFailure::InvalidConfiguration)?
        .len()
        > MAX_RECORD
    {
        return Err(HostFailure::InvalidConfiguration);
    }
    if Instant::now() >= deadline {
        return Err(HostFailure::Timeout);
    }
    let result = launcher
        .launch(policy.backend.as_ref(), call.sandbox, request, deadline)
        .await
        .map_err(|e| match e {
            WorkerFailure::Timeout => HostFailure::Timeout,
            WorkerFailure::Transport => HostFailure::Transport,
            WorkerFailure::Execution => HostFailure::Execution,
            WorkerFailure::InvalidOutput => HostFailure::InvalidOutput,
        })?;
    if Instant::now() >= deadline {
        return Err(HostFailure::Timeout);
    }
    if !result.prompt_text.is_empty()
        || result.vendor_session_id.is_some()
        || result.usage.is_some()
        || !result.root_output.is_object()
        || serde_json::to_vec(&result.root_output)
            .map_err(|_| HostFailure::InvalidOutput)?
            .len()
            > MAX_RECORD
        || !matches!(
            validate_output(
                &schema,
                &result.root_output,
                true,
                &ValidatorOptions::default()
            ),
            Ok(ValidationStatus::Accepted)
        )
    {
        return Err(HostFailure::InvalidOutput);
    }
    Ok(HostOutput {
        root_output: result.root_output,
        provider: "noko-private-workflow".into(),
        model,
    })
}
