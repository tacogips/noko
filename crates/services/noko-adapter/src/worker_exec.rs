//! Execution of requests received by an already confined node worker.
use std::{
    collections::BTreeMap,
    path::Path,
    sync::{Arc, Mutex},
    time::Duration,
};

use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
use noko_sandbox::worker::{
    WorkerEvent, WorkerFailure, WorkerFailureCode, WorkerOutput, WorkerRecord, WorkerRequest,
    WorkerResponse,
};
use noko_session::outputschema::{ValidationStatus, ValidatorOptions, validate_output};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

use crate::stdio_framing::{self, Captured, Invocation, StdioKind};

const MAX_OUTPUT: u64 = 8 * 1024 * 1024;

fn failure(code: WorkerFailureCode, message: impl Into<String>) -> WorkerResponse {
    WorkerResponse {
        events: vec![],
        terminal: WorkerRecord::Failure {
            failure: WorkerFailure {
                code,
                message: message.into(),
                is_retryable: None,
                retry_after_seconds: None,
            },
            vendor_session_id: None,
        },
    }
}

/// Validate a private payload using the same schema validator as the runner.
#[must_use]
pub fn validate_private_output(schema: &Value, payload: &Map<String, Value>) -> bool {
    matches!(
        validate_output(
            schema,
            &Value::Object(payload.clone()),
            true,
            &ValidatorOptions::default()
        ),
        Ok(ValidationStatus::Accepted)
    )
}

/// Execute a worker request with a host-supplied, already verified guest home.
pub async fn execute_worker_request(
    req: WorkerRequest,
    cancel: CancellationToken,
    home: &Path,
) -> WorkerResponse {
    let node = &req.input.node;
    let kind = node
        .backend_fields
        .get("nodeType")
        .or_else(|| node.backend_fields.get("kind"))
        .and_then(Value::as_str)
        .unwrap_or("agent");
    if kind == "agent" {
        let clock = Arc::new(noko_clock::SystemClock);
        let executor = Arc::new(
            noko_ai_agents::driver::dispatch::MultiVendorExecutor::with_default_transport(clock),
        );
        return execute_agent(req, cancel, home, executor).await;
    }
    if kind != "command" {
        let message = match kind {
            "agent" | "plugin" | "scenario" => {
                format!("node worker {kind} execution is unavailable")
            }
            _ => format!(
                "unsupported node kind: {}",
                kind.chars().take(128).collect::<String>()
            ),
        };
        return failure(WorkerFailureCode::PolicyBlocked, message);
    }
    let Some(command) = node.backend_fields.get("command").cloned() else {
        return failure(
            WorkerFailureCode::InvalidInput,
            "command execution required",
        );
    };
    let command = match noko_workflow::model::execution::decode_command(command) {
        Ok(command) => command,
        Err(_) => return failure(WorkerFailureCode::InvalidInput, "invalid command execution"),
    };
    if command.execution_locks.is_some()
        || command.failure_diagnostics.is_some()
        || command.cancellation_policy.is_some()
        || command
            .working_directory
            .as_deref()
            .is_some_and(|dir| Path::new(dir) != home)
    {
        return failure(
            WorkerFailureCode::PolicyBlocked,
            "command policy cannot be applied in the node worker",
        );
    }
    let mut environment = req.input.agent_environment.clone();
    environment.extend(command.environment);
    if environment.keys().any(|key| {
        matches!(key.as_str(), "HOME" | "TMPDIR" | "TMP" | "TEMP")
            || key.starts_with("LD_")
            || key.starts_with("DYLD_")
    }) {
        return failure(
            WorkerFailureCode::PolicyBlocked,
            "command environment overrides guest confinement",
        );
    }
    let mut spec = CommandSpec::new(command.executable);
    spec.args = command.arguments;
    spec.inherit_env = false;
    spec.env = environment.into_iter().collect();
    spec.env
        .push(("HOME".into(), home.to_string_lossy().into_owned()));
    spec.env
        .push(("TMPDIR".into(), home.to_string_lossy().into_owned()));
    spec.dir = Some(home.to_path_buf());
    let invocation = worker_invocation(&req);
    match invocation.line(StdioKind::Command) {
        Ok(line) => spec.stdin = Some(line),
        Err(message) => return failure(WorkerFailureCode::InvalidInput, message),
    }
    spec.env.extend(
        invocation
            .environment()
            .map(|(key, value)| (key.to_owned(), value)),
    );
    spec.stdout_limit = Some(stdio_framing::MAX_STDIO_STDOUT + 1);
    spec.stderr_limit = Some(stdio_framing::MAX_STDIO_STDERR);
    spec.output_limit = Some(stdio_framing::MAX_STDIO_TOTAL);
    let result = match SystemProcessRunner.run(spec, cancel.clone()).await {
        Ok(result) => result,
        Err(_) if cancel.is_cancelled() => {
            return failure(WorkerFailureCode::Timeout, "command execution cancelled");
        }
        Err(_) => return failure(WorkerFailureCode::ProviderError, "command execution failed"),
    };
    if cancel.is_cancelled() {
        return failure(WorkerFailureCode::Timeout, "command execution cancelled");
    }
    // The worker holds no credential registry; nothing is registered to redact.
    let published = stdio_framing::output(
        StdioKind::Command,
        &invocation.node_id,
        &Captured {
            exit_code: result.exit_code,
            stdout: &result.stdout,
            stderr: &result.stderr,
        },
        &noko_redact::Redactor::new(),
    );
    // The worker reply has no way to say that there is no output.
    let payload = match published {
        Ok(payload) => payload.unwrap_or_default(),
        Err(message)
            if result.exit_code != 0
                && result.stdout.len() as u64 <= stdio_framing::MAX_STDIO_STDOUT =>
        {
            return failure(WorkerFailureCode::ProviderError, message);
        }
        Err(message) => return failure(WorkerFailureCode::InvalidOutput, message),
    };
    WorkerResponse {
        events: vec![],
        terminal: WorkerRecord::Result {
            output: WorkerOutput {
                provider: "command".into(),
                model: node.model.clone(),
                prompt_text: req.input.prompt_text.clone(),
                completion_passed: true,
                when: BTreeMap::from([("always".into(), true)]),
                payload,
                usage: None,
            },
            vendor_session_id: None,
        },
    }
}

/// Riela's invocation, from what the worker request carries.
fn worker_invocation(req: &WorkerRequest) -> Invocation {
    let identity = req
        .input
        .execution_identity
        .as_ref()
        .and_then(|identity| serde_json::to_value(identity).ok());
    let text = |value: Option<&Value>, key: &str| {
        value
            .and_then(|value| value.get(key))
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned()
    };
    let merged = Value::Object(req.input.merged_variables.clone());
    Invocation {
        workflow_id: text(Some(&merged), "workflowId"),
        workflow_execution_id: text(identity.as_ref(), "workflowSessionId"),
        step_id: text(identity.as_ref(), "stepId"),
        node_id: req.input.node.id.clone(),
        execution_index: req.input.execution_index,
        variables: req.input.arguments.clone(),
        input: req
            .input
            .merged_variables
            .get("input")
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default(),
    }
}

struct WorkerEvents(Mutex<Vec<WorkerEvent>>);
impl noko_runner::dispatch::AttemptEventSink for WorkerEvents {
    fn on_event(
        &self,
        event: noko_runner::dispatch::ObservedBackendEvent,
    ) -> noko_session::AdapterFuture<'_, ()> {
        Box::pin(async move {
            let metadata = event.payload.as_object().cloned();
            let worker_event = WorkerEvent {
                provider: "agent".into(),
                event_type: event.kind,
                is_delta: event.streamed_text_delta.is_some(),
                channel: None,
                content_delta: event.streamed_text_delta,
                content_snapshot: None,
                tool_name: None,
                usage: None,
                metadata,
                sequence: None,
                at: None,
                backend_session_id: event.backend_session_id.map(|id| id.to_string()),
                activity: None,
            };
            if serde_json::to_vec(&worker_event).map_or(true, |v| v.len() > MAX_OUTPUT as usize) {
                return Err(noko_session::AdapterError(
                    "agent event exceeds worker limit".into(),
                ));
            }
            self.0
                .lock()
                .map_err(|_| noko_session::AdapterError("agent event collection failed".into()))?
                .push(worker_event);
            Ok(())
        })
    }
}

async fn execute_agent(
    req: WorkerRequest,
    cancel: CancellationToken,
    home: &Path,
    executor: Arc<dyn noko_ai_agents::executor::Executor>,
) -> WorkerResponse {
    use noko_runner::{dispatch::AttemptExecutionContext, runner::dispatch::MonitoredKind};
    use noko_session::{ExecutionId, SessionEnvelope, SessionId, StepEnvelope};
    let input = &req.input;
    if !input.mcp_servers.is_empty()
        || req.previous_vendor_session_id.is_some()
        || input.session_policy.is_some()
        || input.node.session_policy.is_some()
    {
        return failure(
            WorkerFailureCode::PolicyBlocked,
            "agent worker session or MCP configuration is unavailable",
        );
    }
    let mut env = input.agent_environment.clone();
    if env.keys().any(|key| {
        matches!(key.as_str(), "HOME" | "TMPDIR" | "TMP" | "TEMP")
            || key.starts_with("LD_")
            || key.starts_with("DYLD_")
    }) {
        return failure(
            WorkerFailureCode::PolicyBlocked,
            "agent environment overrides guest confinement",
        );
    }
    env.insert("HOME".into(), home.to_string_lossy().into_owned());
    env.insert("TMPDIR".into(), home.to_string_lossy().into_owned());
    let host = crate::agent_routes::AgentRouteHost {
        executor,
        env,
        working_dir: home.to_path_buf(),
        clock: Arc::new(noko_clock::SystemClock),
        default_deadline: Duration::from_secs(1800),
        cleanup_timeout: Duration::from_secs(10),
        teardown_timeout: Duration::from_secs(10),
        resume_vendor_session: None,
        tool_kind_grants: BTreeMap::new(),
        sessions: Default::default(),
    };
    let mut payload = input.node.backend_fields.clone();
    payload.remove("kind");
    payload.insert("id".into(), input.node.id.clone().into());
    payload.insert("model".into(), input.node.model.clone().into());
    payload.insert("prompt".into(), input.prompt_text.clone().into());
    if let Some(system) = &input.system_prompt_text {
        payload.insert("systemPrompt".into(), system.clone().into());
    }
    if let Some(output) = &input.node.output
        && let Some(schema) = &output.json_schema
    {
        payload.insert("output".into(), json!({"jsonSchema":schema}));
    }
    let route = match crate::agent_routes::agent_route(&host, &payload) {
        Ok(route) => route,
        Err(error) => return failure(WorkerFailureCode::InvalidInput, error.0),
    };
    let MonitoredKind::Agent { adapter, .. } = route.kind else {
        return failure(WorkerFailureCode::ProviderError, "invalid agent route");
    };
    let events = Arc::new(WorkerEvents(Mutex::new(Vec::new())));
    let ctx = AttemptExecutionContext {
        session_envelope: SessionEnvelope {
            session_id: SessionId::new("worker").expect("static session id"),
        },
        step_envelope: StepEnvelope {
            execution_id: ExecutionId::new("worker").expect("static execution id"),
            step_id: noko_workflow::model::StepId::new("worker").expect("static step id"),
        },
        cancel: cancel.clone(),
        teardown_timeout: Duration::from_secs(10),
        events: events.clone(),
    };
    let result = adapter.execute_monitored(&route.payload, &ctx).await;
    let events = events
        .0
        .lock()
        .map(|mut v| std::mem::take(&mut *v))
        .unwrap_or_default();
    let terminal = match result {
        Ok(outcome) => {
            let Some(payload) = outcome.output.as_object().cloned() else {
                return failure(
                    WorkerFailureCode::InvalidOutput,
                    "agent output must be an object",
                );
            };
            let output = WorkerOutput {
                provider: "agent".into(),
                model: input.node.model.clone(),
                prompt_text: input.prompt_text.clone(),
                completion_passed: true,
                when: BTreeMap::from([("always".into(), true)]),
                payload,
                usage: None,
            };
            WorkerRecord::Result {
                output,
                vendor_session_id: None,
            }
        }
        Err(_) if cancel.is_cancelled() => {
            return failure(WorkerFailureCode::Timeout, "agent execution cancelled");
        }
        Err(_) => return failure(WorkerFailureCode::ProviderError, "agent execution failed"),
    };
    if serde_json::to_vec(&terminal).map_or(true, |v| v.len() > MAX_OUTPUT as usize) {
        return failure(
            WorkerFailureCode::InvalidOutput,
            "agent output exceeds worker limit",
        );
    }
    WorkerResponse {
        events: events.into_iter().map(Box::new).collect(),
        terminal,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_ai_agents::{
        core::{AgentEvent, TurnResult},
        executor::{ScriptedExecutor, ScriptedSession, ScriptedStep},
    };
    #[tokio::test]
    async fn worker_exec_agent_scripted_events_and_result() {
        let session = ScriptedSession::new(
            vec![ScriptedStep::Event(AgentEvent::TextDelta("hello".into()))],
            TurnResult {
                result_text: "finished".into(),
                vendor_session_id: None,
                usage: None,
                stop_reason: "end_turn".into(),
            },
        );
        let executor = Arc::new(ScriptedExecutor::new(vec![session]));
        let req: WorkerRequest = serde_json::from_value(json!({"version":4,"capabilities":["validation-rejection"],"input":{"node":{"id":"fixture","model":"fixture","executionBackend":"codex-agent"},"promptText":"fixture","arguments":{},"mergedVariables":{},"agentEnvironment":{},"executionIndex":1},"supervisorMode":false})).unwrap();
        let home = tempfile::tempdir().unwrap();
        let response = execute_agent(req, CancellationToken::new(), home.path(), executor).await;
        assert!(
            response
                .events
                .iter()
                .any(|e| e.content_delta.as_deref() == Some("hello"))
        );
        match response.terminal {
            WorkerRecord::Result { output, .. } => assert_eq!(output.payload["text"], "finished"),
            _ => panic!("expected result"),
        }
    }
}
