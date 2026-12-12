//! Execute a built-in or installed node.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use std::{collections::BTreeMap, future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct RunNode {
    identifier: String,
    options: BTreeMap<String, String>,
    plugin_allow: Vec<String>,
    plugin_deny: Vec<String>,
}
pub(crate) fn help(_: TopLevel) -> &'static str {
    "Usage: noko rrun <node-id> [options]\nOptions: --variables JSON|@FILE --mock-scenario FILE --config JSON --env JSON --sandbox MODE --sandbox-options JSON --sandbox-allow-plugin-bin EXE --sandbox-deny-plugin-bin EXE --sandbox-plugin-max-tier read|write|admin --output json|text"
}
pub(crate) fn parse(_: TopLevel, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut identifier = None;
    let mut options = BTreeMap::new();
    let mut plugin_allow = Vec::new();
    let mut plugin_deny = Vec::new();
    while let Some(token) = scanner.next_token() {
        let (name, value) = match token {
            Token::Positional(s) if identifier.is_none() => {
                identifier = Some(s);
                continue;
            }
            Token::LongFlag(s) => {
                let v = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                (s, v)
            }
            Token::AttachedValue { flag, value } if !value.is_empty() => (flag, value),
            _ => return Err(UsageError("invalid node run arguments".into())),
        };
        if name == "sandbox-allow-plugin-bin" {
            plugin_allow.push(value);
            continue;
        }
        if name == "sandbox-deny-plugin-bin" {
            plugin_deny.push(value);
            continue;
        }
        match name.as_str() {
            "variables" | "mock-scenario" | "config" | "env" | "sandbox-options" => {}
            "sandbox-plugin-max-tier" if matches!(value.as_str(), "read" | "write" | "admin") => {}
            "sandbox" if matches!(value.as_str(), "auto" | "seatbelt" | "bubblewrap") => {}
            "output" if matches!(value.as_str(), "json" | "text") => {}
            _ => return Err(UsageError(format!("invalid option --{name}"))),
        }
        if options.insert(name.clone(), value).is_some() {
            return Err(UsageError(format!("duplicate --{name}")));
        }
    }
    Ok(Box::new(RunNode {
        identifier: identifier.ok_or_else(|| UsageError(help(TopLevel::Rrun).into()))?,
        options,
        plugin_allow,
        plugin_deny,
    }))
}
impl Invocation for RunNode {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            match self.run(ctx, cancel).await {
                Ok(()) => ExitStatus::Success,
                Err(e) => {
                    eprintln!("{e}");
                    if e.starts_with("INVALID_EXECUTION:") {
                        ExitStatus::Usage
                    } else {
                        ExitStatus::Failure
                    }
                }
            }
        })
    }
}
impl RunNode {
    async fn run(&self, ctx: &Composition, cancel: CancellationToken) -> Result<(), String> {
        use crate::composition::{
            execution::{
                build::{self, LocalExecutionConfig},
                host_overrides::{HostOverrides, PluginBinPolicy, SandboxAssertion},
                resolve,
            },
            session_store::LocalSessionStore,
        };
        use noko_graphql::{
            execution::{ExecuteWorkflowInput, LaunchControls},
            registry::WorkflowJsonObject,
        };
        use noko_registry::catalog::WorkflowScope;
        let parse = |name: &str| -> Result<serde_json::Value, String> {
            match self.options.get(name) {
                Some(value) => {
                    let text = if let Some(path) = value.strip_prefix('@') {
                        std::fs::read_to_string(path).map_err(|e| e.to_string())?
                    } else {
                        value.clone()
                    };
                    serde_json::from_str(&text).map_err(|e| e.to_string())
                }
                None => Ok(serde_json::json!({})),
            }
        };
        let vars =
            WorkflowJsonObject::new(parse("variables")?).ok_or("variables must be an object")?;
        let config = parse("config")?;
        let env = if self.options.contains_key("env") {
            serde_json::from_value(parse("env")?)
                .map_err(|e| format!("INVALID_EXECUTION: env must be an object of strings: {e}"))?
        } else {
            BTreeMap::new()
        };
        let sandbox = match self.options.get("sandbox").map(String::as_str) {
            Some("auto") => Some(SandboxAssertion::Auto),
            Some("seatbelt") => Some(SandboxAssertion::Seatbelt),
            Some("bubblewrap") => Some(SandboxAssertion::Bubblewrap),
            _ => None,
        };
        let sandbox_timeout = if self.options.contains_key("sandbox-options") {
            let value = parse("sandbox-options").map_err(|e| format!("INVALID_EXECUTION: {e}"))?;
            let object = value
                .as_object()
                .ok_or("INVALID_EXECUTION: sandbox options must be an object with timeoutMs")?;
            if object.keys().any(|key| key != "timeoutMs") {
                return Err("INVALID_EXECUTION: allowed sandbox option: timeoutMs".into());
            }
            object
                .get("timeoutMs")
                .map(|value| {
                    value
                        .as_u64()
                        .filter(|n| *n > 0)
                        .map(std::time::Duration::from_millis)
                        .ok_or("INVALID_EXECUTION: timeoutMs must be a positive integer")
                })
                .transpose()?
        } else {
            None
        };
        let host = HostOverrides {
            env,
            sandbox,
            sandbox_timeout,
            plugin_bins: PluginBinPolicy {
                allow: self.plugin_allow.clone(),
                deny: self.plugin_deny.clone(),
                max_tier: self.options.get("sandbox-plugin-max-tier").cloned(),
            },
            ..Default::default()
        };
        let runtime_cfg = ctx
            .runtime_config()
            .map_err(|e| format!("INVALID_EXECUTION: {e}"))?;
        let store = LocalSessionStore::open(ctx).map_err(|e| match e {
            crate::composition::session_store::SessionStoreError::Config(err) => {
                format!("INVALID_EXECUTION: {err}")
            }
            other => other.to_string(),
        })?;
        let reference = resolve::WorkflowRef::Registered(self.identifier.clone());
        let (execution, workflow_name, _) = build::build_standalone_with_overrides(
            ctx,
            LocalExecutionConfig {
                sandbox_policy: None,
                working_dir: ctx.cwd.clone(),
                store,
                artifact_root: runtime_cfg.paths.artifact_root.clone(),
                scenario: self.options.get("mock-scenario").map(Into::into),
                workflow_ref: reference,
                scope: WorkflowScope::Auto,
            },
            &self.identifier,
            config,
            &host,
        )
        .await
        .map_err(|e| match e {
            build::BuildError::Usage(message) => format!("INVALID_EXECUTION: {message}"),
            build::BuildError::Rejected(rejection) if rejection.code == "INVALID_EXECUTION" => {
                format!("INVALID_EXECUTION: {}", rejection.message)
            }
            other => other.to_string(),
        })?;
        let input = ExecuteWorkflowInput {
            topic: None,
            workflow_name,
            runtime_variables: Some(vars),
            instance_identity: None,
            node_patch: None,
            max_steps: None,
            max_concurrency: None,
            max_loop_iterations: None,
            disable_default_loop_guard: None,
            default_timeout_ms: None,
            bot_id: None,
            stall_recovery: None,
        };
        let result = execution
            .run_standalone_node(
                input,
                LaunchControls {
                    cancel: Some(cancel),
                    session_started: None,
                },
            )
            .await
            .map_err(|e| e.message)?;
        let id = noko_session::SessionId::new(&result.session_id).map_err(|e| e.to_string())?;
        let snapshot = execution
            .snapshot(&id)
            .map_err(|e| e.to_string())?
            .ok_or("session snapshot unavailable")?;
        let output = snapshot
            .executions
            .iter()
            .rev()
            .find_map(|e| e.accepted_output.clone())
            .unwrap_or(serde_json::Value::Null);
        match self
            .options
            .get("output")
            .map(String::as_str)
            .unwrap_or("text")
        {
            "json" => {
                let mut output = serde_json::json!({"sessionId": result.session_id, "status": result.status, "output": output});
                output.sort_all_objects();
                println!("{output}");
            }
            "table" => println!("OUTPUT\n{output}"),
            _ => println!("{output}"),
        }
        if result.exit_code != 0 {
            return Err("node execution failed".into());
        }
        Ok(())
    }
}
