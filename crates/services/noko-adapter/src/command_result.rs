//! Host-authorized command-result execution.
mod admitted;
mod projection;
pub use admitted::{AdmittedExecution, CommandLifecycle, run_admitted, run_admitted_with_custody};

use crate::workflow_plugin::{BuiltinWorkflow, data::render_config};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, TerminationProfile};
use noko_sandbox::AdmissionPool;
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use serde_json::{Map, Value, json};
use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, SystemTime},
};

/// Trusted policy and dependencies. Paths in the executable set and roots must be canonical.
pub struct CommandResultHost {
    /// Workflow whose host-provided policy this instance enforces.
    pub workflow_id: noko_workflow::model::WorkflowId,
    pub executables: BTreeSet<PathBuf>,
    pub working_roots: Vec<PathBuf>,
    pub base_directory: PathBuf,
    pub env_allowlist: BTreeSet<String>,
    /// Whether authored argument templates may incorporate input.
    pub allow_templated_arguments: bool,
    pub timeout_ceiling: Duration,
    pub runner: Arc<dyn ProcessRunner>,
    pub pool: Arc<AdmissionPool>,
    pub weight: u8,
    pub lifecycle: Arc<CommandLifecycle>,
    pub fallback: Arc<dyn BuiltinWorkflow>,
}
fn invalid() -> AdapterError {
    AdapterError("invalid bounded command-result configuration".into())
}
fn bounded(value: &Value, max: usize) -> bool {
    serde_json::to_vec(value).is_ok_and(|v| v.len() <= max)
}
fn number(c: &Map<String, Value>, key: &str, default: u64, max: u64) -> Result<u64, AdapterError> {
    let n = match c.get(key) {
        Some(v) => v.as_u64().ok_or_else(invalid)?,
        None => default,
    };
    if n == 0 || n > max {
        return Err(invalid());
    }
    Ok(n)
}
fn text(value: &Value, max: usize) -> Result<&str, AdapterError> {
    let s = value.as_str().ok_or_else(invalid)?;
    if s.len() > max || s.contains('\0') {
        return Err(invalid());
    }
    Ok(s)
}
fn env_key(s: &str) -> bool {
    let mut chars = s.bytes();
    chars
        .next()
        .is_some_and(|c| c == b'_' || c.is_ascii_alphabetic())
        && chars.all(|c| c == b'_' || c.is_ascii_alphanumeric())
        && !s.starts_with("NOKO_")
        && !s.starts_with("RIELA_")
        && !s.starts_with("LD_")
        && !s.starts_with("DYLD_")
        && s != "PATH"
        && s != "IFS"
}
impl CommandResultHost {
    fn validate_policy(&self) -> Result<(), AdapterError> {
        if self.timeout_ceiling.is_zero() || self.weight == 0 || self.working_roots.is_empty() {
            return Err(invalid());
        }
        for root in &self.working_roots {
            if root.parent().is_none()
                || root.canonicalize().ok().as_ref() != Some(root)
                || !root.is_dir()
            {
                return Err(invalid());
            }
        }
        if self.base_directory.canonicalize().ok().as_ref() != Some(&self.base_directory)
            || !self
                .working_roots
                .iter()
                .any(|root| self.base_directory.starts_with(root))
            || !self.base_directory.is_dir()
        {
            return Err(invalid());
        }
        for exe in &self.executables {
            if exe.canonicalize().ok().as_ref() != Some(exe) || !exe.is_file() {
                return Err(invalid());
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                if exe.metadata().map_err(|_| invalid())?.permissions().mode() & 0o111 == 0 {
                    return Err(invalid());
                }
            }
        }
        Ok(())
    }
    async fn run(
        &self,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
    ) -> Result<NodeOutcome, AdapterError> {
        if !cfg!(unix) {
            return Err(AdapterError(
                "command execution unsupported on this platform".into(),
            ));
        }
        if request.cancel.is_cancelled() {
            return Err(AdapterError("plugin invocation cancelled".into()));
        }
        if authored.version.is_some_and(|v| v != "1") {
            return Err(invalid());
        }
        let raw = authored.config.ok_or_else(invalid)?;
        if !self.allow_templated_arguments
            && raw
                .get("arguments")
                .is_some_and(|v| v.to_string().contains("{{"))
        {
            return Err(invalid());
        }
        self.validate_policy()?;
        let c = render_config("noko/command-result", raw, &request.input)?;
        if c.keys().any(|k| {
            ![
                "executable",
                "arguments",
                "environment",
                "workingDirectory",
                "timeoutMs",
                "cancellationPolicy",
                "maximumStdoutBytes",
                "stdoutSchema",
                "context",
            ]
            .contains(&k.as_str())
        }) || !bounded(&Value::Object(c.clone()), 1_000_000)
        {
            return Err(invalid());
        }
        let exe = Path::new(text(c.get("executable").ok_or_else(invalid)?, 4096)?);
        if !exe.is_absolute() || !self.executables.contains(exe) {
            return Err(invalid());
        }
        let args = match c.get("arguments") {
            None => vec![],
            Some(Value::Array(a)) if a.len() <= 1024 => a
                .iter()
                .map(|x| text(x, 32768).map(str::to_owned))
                .collect::<Result<Vec<_>, _>>()?,
            _ => return Err(invalid()),
        };
        let mut env = vec![];
        if let Some(v) = c.get("environment") {
            let map = v
                .as_object()
                .filter(|m| m.len() <= 128)
                .ok_or_else(invalid)?;
            for (k, v) in map {
                if !env_key(k) || !self.env_allowlist.contains(k) {
                    return Err(invalid());
                }
                env.push((k.clone(), text(v, 32768)?.to_owned()));
            }
        }
        let dir = match c.get("workingDirectory") {
            Some(v) => {
                let s = text(v, 4096)?;
                if s.is_empty() {
                    return Err(invalid());
                }
                self.base_directory.join(s)
            }
            None => self.base_directory.clone(),
        }
        .canonicalize()
        .map_err(|_| invalid())?;
        if !self.working_roots.iter().any(|r| dir.starts_with(r)) {
            return Err(invalid());
        }
        let timeout = Duration::from_millis(number(&c, "timeoutMs", 120_000, 7_200_000)?)
            .min(self.timeout_ceiling);
        let max = number(&c, "maximumStdoutBytes", 65_536, 1_000_000)?;
        let termination = match c.get("cancellationPolicy").map(|v| v.as_str()) {
            None | Some(Some("terminate-group")) => TerminationProfile::TerminateGroup,
            _ => return Err(invalid()),
        };
        let context = c.get("context").cloned().unwrap_or(Value::Null);
        if !bounded(&context, 4096) || timeout.is_zero() || self.weight == 0 {
            return Err(invalid());
        }
        let schema = c.get("stdoutSchema");
        if let Some(s) = schema
            && (s.get("type").and_then(Value::as_str) != Some("object")
                || !bounded(s, 65_536)
                || noko_workflow::validate::validate_output_schema(s).is_err())
        {
            return Err(invalid());
        }
        let deadline = tokio::time::Instant::now()
            .checked_add(timeout)
            .ok_or_else(invalid)?;
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        let mut spec = CommandSpec::new(exe);
        spec.args = args;
        spec.env = env;
        spec.inherit_env = false;
        spec.dir = Some(dir);
        spec.stdin = Some(vec![]);
        spec.termination = termination;
        spec.stdout_limit = Some(max + 1);
        spec.stderr_limit = Some(0);
        spec.output_limit = Some(max + 1);
        spec.deadline = SystemTime::now().checked_add(remaining).map(Into::into);
        let report = run_admitted(
            &self.lifecycle,
            &self.pool,
            &self.runner,
            self.weight,
            deadline,
            spec,
            &request.cancel,
        )
        .await?;
        if request.cancel.is_cancelled() {
            return Err(AdapterError("plugin invocation cancelled".into()));
        }
        let output = match report.result {
            Err(ProcrunError::Cancelled) => {
                return Err(AdapterError("plugin invocation cancelled".into()));
            }
            Err(ProcrunError::Timeout) => json!({"status":"timed_out","context":context}),
            Err(_) => json!({"status":"unavailable","context":context}),
            Ok(r) => {
                let stdout = String::from_utf8(r.stdout);
                if r.truncated
                    || r.stdout_invalid_utf8
                    || r.stdout_retained_bytes > max
                    || stdout.is_err()
                {
                    json!({"status":"invalid_summary","context":context})
                } else {
                    let s = stdout.map_err(|_| invalid())?;
                    let selected = match schema {
                        Some(schema) => serde_json::from_str::<Value>(&s)
                            .ok()
                            .and_then(|v| projection::project(&v, schema, 0))
                            .and_then(|v| serde_json::to_string(&v).ok()),
                        None => Some(s),
                    };
                    match selected {
                        Some(s) => {
                            json!({"status":"completed","exit_code":r.exit_code,"stdout":s,"context":context})
                        }
                        None => json!({"status":"invalid_summary","context":context}),
                    }
                }
            }
        };
        Ok(NodeOutcome { output })
    }
}
impl BuiltinWorkflow for CommandResultHost {
    fn supports_step_timeout(
        &self,
        workflow_id: &noko_workflow::model::WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        workflow_id == &self.workflow_id
            && !self.timeout_ceiling.is_zero()
            && matches!(target, noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id } if canonical_id.as_str() == "noko/command-result")
    }
    fn step_teardown_verified(
        &self,
        workflow_id: &noko_workflow::model::WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        if !self.supports_step_timeout(workflow_id, target) {
            return false;
        }
        self.lifecycle.teardown_verified()
    }

    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_authored(id, request, PluginAuthoredContext::default())
    }
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id == "noko/command-result" {
            Box::pin(async { Err(AdapterError("validated workflow identity required".into())) })
        } else {
            self.fallback.execute_authored(id, request, authored)
        }
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a noko_workflow::model::WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id == "noko/command-result" {
            if workflow_id != &self.workflow_id {
                return Box::pin(async {
                    Err(AdapterError("invalid or unauthorized workflow".into()))
                });
            }
            Box::pin(self.run(request, authored))
        } else {
            self.fallback
                .execute_for_workflow(id, request, authored, workflow_id)
        }
    }
}
