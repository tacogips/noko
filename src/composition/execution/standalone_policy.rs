//! Narrow-only assertions for standalone actions.
use super::host_overrides::{HostOverrides, SandboxAssertion};
use noko_plugin::{manifest::SandboxMode, resolution::ResolvedWorkflowAction};

pub(super) fn check(action: &ResolvedWorkflowAction, host: &HostOverrides) -> Result<(), String> {
    let (mode, executable, workflow) = match action {
        ResolvedWorkflowAction::Builtin(_) => (None, None, action.workflow_id()),
        ResolvedWorkflowAction::External(action) => (
            Some(action.sandbox_mode()),
            action
                .pinned_executable()
                .file_name()
                .and_then(|v| v.to_str()),
            action.workflow_id(),
        ),
    };
    if let Some(requested) = host.sandbox {
        let native = if cfg!(target_os = "macos") {
            SandboxAssertion::Seatbelt
        } else {
            SandboxAssertion::Bubblewrap
        };
        if requested != SandboxAssertion::Auto
            && (mode.is_none()
                || requested != native
                || !matches!(
                    (requested, mode),
                    (
                        SandboxAssertion::Seatbelt,
                        Some(SandboxMode::Auto | SandboxMode::Seatbelt)
                    ) | (
                        SandboxAssertion::Bubblewrap,
                        Some(SandboxMode::Auto | SandboxMode::Bubblewrap)
                    )
                ))
        {
            return Err("sandbox assertion is incompatible with the action".into());
        }
    }
    if let Some(name) = executable {
        let policy = &host.plugin_bins;
        if policy.deny.iter().any(|v| v == name)
            || (!policy.allow.is_empty() && !policy.allow.iter().any(|v| v == name))
        {
            return Err("plugin executable is denied by policy".into());
        }
        let tier = noko_plugin::catalog::official_binding(workflow).map_or(2, |binding| {
            if binding.executable.ends_with("-reader") {
                0
            } else if binding.executable.ends_with("-admin") {
                2
            } else {
                1
            }
        });
        if let Some(max) = &policy.max_tier {
            let max = match max.as_str() {
                "read" => 0,
                "write" => 1,
                "admin" => 2,
                _ => return Err("invalid plugin maximum tier".into()),
            };
            if tier > max {
                return Err("plugin executable exceeds maximum tier".into());
            }
        }
    }
    Ok(())
}

/// Generic standalone action protocol: JSON input on stdin and JSON output.
struct StandaloneCommand;
impl noko_adapter::workflow_plugin::WorkflowCommand for StandaloneCommand {
    fn arguments(
        &self,
        _: &noko_workflow::plugin::AuthorizedPluginTarget,
        _: &noko_session::PluginExecutionRequest,
    ) -> Result<Vec<String>, noko_session::AdapterError> {
        Ok(vec![])
    }
    fn project(
        &self,
        _: &noko_workflow::plugin::AuthorizedPluginTarget,
        request: &noko_session::PluginExecutionRequest,
        _: noko_session::PluginAuthoredContext<'_>,
    ) -> Result<noko_adapter::workflow_plugin::WorkflowCommandRequest, noko_session::AdapterError>
    {
        let mut input = request.input.clone();
        input.sort_all_objects();
        Ok(noko_adapter::workflow_plugin::WorkflowCommandRequest {
            arguments: vec![],
            stdin: Some(
                serde_json::to_vec(&input)
                    .map_err(|_| noko_session::AdapterError("invalid action input".into()))?,
            ),
        })
    }
    fn output(
        &self,
        _: &noko_workflow::plugin::AuthorizedPluginTarget,
        stdout: &[u8],
    ) -> Result<serde_json::Value, noko_session::AdapterError> {
        serde_json::from_slice(stdout)
            .map_err(|_| noko_session::AdapterError("invalid action output".into()))
    }
}
struct NoBuiltin;
impl noko_adapter::workflow_plugin::BuiltinWorkflow for NoBuiltin {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a noko_session::PluginExecutionRequest,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async { Err(noko_session::AdapterError("built-in unavailable".into())) })
    }
}
/// Standalone actions retain their scoped plugin API listener for the adapter lifetime.
pub(super) struct StandaloneAdapter {
    inner: noko_adapter::workflow_plugin::owned::OwnedWorkflowPluginAdapter,
    _listener: std::sync::Arc<crate::composition::serve::standalone::PluginListener>,
}

impl noko_session::PluginResolver for StandaloneAdapter {
    fn resolve(
        &self,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> Result<noko_session::PluginAction, noko_session::PluginError> {
        noko_session::PluginResolver::resolve(&self.inner, target)
    }
}

impl noko_session::PluginExecutor for StandaloneAdapter {
    fn execute<'a>(
        &'a self,
        _: &'a noko_workflow::plugin::AuthorizedPluginTarget,
        _: &'a noko_session::PluginExecutionRequest,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async {
            Err(noko_session::AdapterError(
                "validated workflow identity required".into(),
            ))
        })
    }

    fn execute_for_step<'a>(
        &'a self,
        target: &'a noko_workflow::plugin::AuthorizedPluginTarget,
        request: &'a noko_session::PluginExecutionRequest,
        _: noko_session::PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async move {
            use noko_session::PluginResolver as _;
            use noko_workflow::plugin::AuthorizedPluginTarget;
            let error = || noko_session::AdapterError("plugin unavailable".into());
            if context.workflow_id != &self.inner.workflow_id {
                return Err(error());
            }
            self.resolve(target).map_err(|_| error())?;
            let AuthorizedPluginTarget::ManifestAction {
                package_id,
                action_name,
                version,
                integrity_digest,
            } = target
            else {
                return Err(error());
            };
            let binding = self
                .inner
                .bindings
                .iter()
                .find(|b| &b.package == package_id && &b.action == action_name)
                .ok_or_else(error)?;
            let stores: Vec<_> = self
                .inner
                .stores
                .iter()
                .map(std::sync::Arc::as_ref)
                .collect();
            let resolver =
                noko_plugin::resolution::PluginResolver::new(&stores, &self.inner.admission);
            let ResolvedWorkflowAction::External(action) = resolver
                .resolve_manifest_action(&binding.workflow)
                .map_err(|_| error())?
            else {
                return Err(error());
            };
            let authorized = noko_plugin::launcher::AuthorizedAction {
                workflow: &binding.workflow,
                plugin: action.plugin_id(),
                action: action_name,
                version,
                manifest_digest: integrity_digest,
                executable: action.pinned_executable(),
                resolved: &action,
            };
            let mut input = request.input.clone();
            input.sort_all_objects();
            let input = serde_json::to_vec(&input).map_err(|_| error())?;
            let policy = noko_adapter::workflow_plugin::pinned_policy::PinnedLaunchPolicy::new(
                &self.inner.host.app_root,
                &stores,
                action.plugin_id(),
                action.pinned_executable(),
                noko_adapter::workflow_plugin::pinned_policy::required_tier(
                    action.declared_host_scopes(),
                    false,
                )
                .map_err(noko_session::AdapterError)?,
            )
            .map_err(|error| noko_session::AdapterError(error.to_string()))?;
            let authorize = |path: &std::path::Path| {
                policy
                    .authorize(path)
                    .map(|permit| Box::new(permit) as Box<dyn Send>)
                    .map_err(|_| noko_plugin::launcher::PluginLaunchError::EntryUnavailable)
            };
            let launcher = noko_plugin::launcher::PluginLauncher::new(
                &self.inner.registry,
                &stores,
                &self.inner.admission,
                &self.inner.host,
                &authorize,
            );
            let mut options =
                noko_plugin::launcher::PluginLaunchOptions::isolated(self.inner.timeout);
            options.caller_ceiling = noko_plugin::invocation::ScopeSet::new(
                action.declared_host_scopes().iter().cloned(),
            )
            .map_err(|error| noko_session::AdapterError(error.to_string()))?;
            let result = launcher
                .run_authorized_action_with_stdin(
                    &authorized,
                    options,
                    &input,
                    request.cancel.clone(),
                )
                .await
                .map_err(|e| noko_session::AdapterError(e.to_string()))?;
            if result.exit_code != 0 || result.signaled || result.truncated {
                return Err(noko_session::AdapterError(
                    "plugin process failed or output exceeded policy".into(),
                ));
            }
            let value = serde_json::from_slice(&result.stdout)
                .map_err(|_| noko_session::AdapterError("invalid action output".into()))?;
            Ok(noko_session::NodeOutcome { output: value })
        })
    }
}

pub(super) async fn adapter<F, B>(
    ctx: &crate::composition::Composition,
    working: &std::path::Path,
    id: noko_workflow::model::WorkflowId,
    ports: &noko_server::builtin_execution::BuiltinPorts<F, B>,
) -> Result<StandaloneAdapter, noko_graphql::execution::ExecutionRejection> {
    let listener = crate::composition::serve::standalone::PluginListener::shared(ctx, working)
        .await
        .map_err(|message| noko_graphql::execution::ExecutionRejection {
            code: "PLUGIN_UNAVAILABLE".into(),
            message,
        })?;
    let mut host = (ports.launch)();
    host.api_url = Some(listener.api_url.clone());
    Ok(StandaloneAdapter {
        inner: noko_adapter::workflow_plugin::owned::OwnedWorkflowPluginAdapter {
            workflow_id: id,
            stores: ports.stores.clone(),
            admission: (ports.admission)()?,
            registry: listener.registry.clone(),
            host,
            bindings: (ports.bindings)(),
            commands: std::sync::Arc::new(StandaloneCommand),
            builtins: std::sync::Arc::new(NoBuiltin),
            git_commit: None,
            git_transport: None,
            caller_ceiling: Default::default(),
            timeout: ports.timeout,
        },
        _listener: listener,
    })
}

/// Listener-launched actions use the listener's invocation registry and IPC host.
pub(super) fn serve_adapter<F, B>(
    id: noko_workflow::model::WorkflowId,
    ports: &noko_server::builtin_execution::BuiltinPorts<F, B>,
) -> Result<
    noko_adapter::workflow_plugin::owned::OwnedWorkflowPluginAdapter,
    noko_graphql::execution::ExecutionRejection,
> {
    Ok(
        noko_adapter::workflow_plugin::owned::OwnedWorkflowPluginAdapter {
            workflow_id: id,
            stores: ports.stores.clone(),
            admission: (ports.admission)()?,
            registry: ports.registry.clone(),
            host: (ports.launch)(),
            bindings: (ports.bindings)(),
            commands: std::sync::Arc::new(StandaloneCommand),
            builtins: std::sync::Arc::new(NoBuiltin),
            git_commit: None,
            git_transport: None,
            caller_ceiling: Default::default(),
            timeout: ports.timeout,
        },
    )
}
