//! Workflow plugin dispatch through the admitted registry and confined launcher.

use std::time::Duration;

use launch_options::{WorkflowLaunchContext, WorkflowLaunchPolicy};

use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::{AuthorizedAction, PluginLaunchHost, PluginLaunchOptions, PluginLauncher},
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::PluginId,
    registry::{ManifestDigest, PluginStore},
    resolution::{PluginResolver as RegistryResolver, ResolvedWorkflowAction},
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAction, PluginAuthoredContext, PluginError,
    PluginExecutionRequest,
};
use noko_workflow::plugin::AuthorizedPluginTarget;

/// Host-provided mapping from an authorized package action to its workflow name.
pub struct WorkflowBinding {
    pub workflow: String,
    pub package: String,
    pub action: String,
}

/// Command arguments and optional bytes to send to the confined child on stdin.
pub struct WorkflowCommandRequest {
    pub arguments: Vec<String>,
    pub stdin: Option<Vec<u8>>,
}

/// Trusted command-specific translation. The request contains projected attachments and operation ID.
pub trait WorkflowCommand: Send + Sync {
    fn arguments(
        &self,
        target: &AuthorizedPluginTarget,
        request: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError>;

    /// Project an authorized request and authored context into a command invocation.
    /// Existing implementations retain their argument-only behavior by default.
    fn project(
        &self,
        target: &AuthorizedPluginTarget,
        request: &PluginExecutionRequest,
        _authored: PluginAuthoredContext<'_>,
    ) -> Result<WorkflowCommandRequest, AdapterError> {
        Ok(WorkflowCommandRequest {
            arguments: self.arguments(target, request)?,
            stdin: None,
        })
    }
    fn output(
        &self,
        target: &AuthorizedPluginTarget,
        stdout: &[u8],
    ) -> Result<serde_json::Value, AdapterError>;
}

/// Host-specific implementation of canonical built-ins.
pub trait BuiltinWorkflow: Send + Sync {
    /// Whether this trusted host can enforce a runner deadline for this route.
    fn supports_step_timeout(
        &self,
        _workflow_id: &noko_workflow::model::WorkflowId,
        _target: &AuthorizedPluginTarget,
    ) -> bool {
        false
    }
    /// Whether command teardown has been proven after invocation.
    fn step_teardown_verified(
        &self,
        _workflow_id: &noko_workflow::model::WorkflowId,
        _target: &AuthorizedPluginTarget,
    ) -> bool {
        false
    }

    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome>;

    /// Execute with validated authored configuration, if available.
    fn execute_configured<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        _configuration: Option<&'a serde_json::Map<String, serde_json::Value>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute(id, request)
    }

    /// Execute with authored version and configuration, preserving legacy overrides.
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_configured(id, request, authored.config)
    }

    /// Execute after the runner has validated the workflow identity.
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        _workflow_id: &'a noko_workflow::model::WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_authored(id, request, authored)
    }
    /// Execute with runner-selected invocation provenance.
    fn execute_for_step<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_for_workflow(id, request, authored, context.workflow_id)
    }
}

/// Trusted host dependencies and policy ceiling for workflow execution.
pub struct WorkflowPluginAdapter<'a> {
    pub stores: &'a [&'a PluginStore],
    pub admission: &'a PluginAdmission,
    pub registry: &'a PluginInvocationRegistry,
    pub host: &'a PluginLaunchHost,
    pub bindings: &'a [WorkflowBinding],
    pub commands: &'a dyn WorkflowCommand,
    pub builtins: &'a dyn BuiltinWorkflow,
    pub caller_ceiling: ScopeSet,
    pub timeout: Duration,
}

struct BoundAction<'a> {
    workflow: &'a str,
    plugin: PluginId,
    resolved: Box<noko_plugin::resolution::ResolvedAction>,
}

/// Adapter wrapper enabling host-approved launch context for validated workflows.
pub struct TrustedWorkflowPluginAdapter<'a, 'host> {
    adapter: &'a WorkflowPluginAdapter<'host>,
    policy: &'a dyn WorkflowLaunchPolicy,
}

impl<'host> WorkflowPluginAdapter<'host> {
    /// Opt into a trusted host policy without changing the isolated default.
    pub fn with_launch_policy<'a>(
        &'a self,
        policy: &'a dyn WorkflowLaunchPolicy,
    ) -> TrustedWorkflowPluginAdapter<'a, 'host> {
        TrustedWorkflowPluginAdapter {
            adapter: self,
            policy,
        }
    }
    fn bind<'a>(
        &'a self,
        target: &AuthorizedPluginTarget,
    ) -> Result<Option<BoundAction<'a>>, PluginError> {
        let resolver = RegistryResolver::new(self.stores, self.admission);
        match target {
            AuthorizedPluginTarget::BuiltIn { canonical_id } => {
                match resolver.resolve(canonical_id.as_str()) {
                    Ok(ResolvedWorkflowAction::Builtin(id)) if id == canonical_id.as_str() => {
                        Ok(None)
                    }
                    _ => Err(PluginError("built-in unavailable".into())),
                }
            }
            AuthorizedPluginTarget::ManifestAction {
                package_id,
                action_name,
                version,
                integrity_digest,
            } => {
                let mut matching = self.bindings.iter().filter(|binding| {
                    binding.package == *package_id && binding.action == *action_name
                });
                let binding = matching
                    .next()
                    .ok_or_else(|| PluginError("action unavailable".into()))?;
                if matching.next().is_some() {
                    return Err(PluginError("action ambiguous".into()));
                }
                let plugin = PluginId::parse(package_id)
                    .map_err(|_| PluginError("action unavailable".into()))?;
                let digest = ManifestDigest::try_from(integrity_digest.clone())
                    .map_err(|_| PluginError("action unavailable".into()))?;
                let Ok(ResolvedWorkflowAction::External(action)) =
                    resolver.resolve_manifest_action(&binding.workflow)
                else {
                    return Err(PluginError("action unavailable".into()));
                };
                if action.plugin_id() != &plugin
                    || action.action_name() != action_name
                    || action.workflow_id() != binding.workflow
                {
                    return Err(PluginError("action unavailable".into()));
                }
                let mut found = false;
                for store in self.stores {
                    let snapshot = store
                        .read()
                        .map_err(|_| PluginError("registry unavailable".into()))?;
                    let Some(record) = snapshot.get(&plugin) else {
                        continue;
                    };
                    if record.root_path() != action.plugin_root() {
                        continue;
                    }
                    if found || !record.enabled() || record.manifest_digest() != digest {
                        return Err(PluginError("action unavailable".into()));
                    }
                    let admitted = PluginLifecycle::new(store, self.admission)
                        .admit_enabled(&plugin)
                        .map_err(|_| PluginError("action unavailable".into()))?;
                    if admitted.manifest().version().to_string() != *version
                        || admitted.manifest_digest() != digest
                        || admitted
                            .action(action_name)
                            .is_none_or(|pin| pin.path() != action.pinned_executable())
                    {
                        return Err(PluginError("action unavailable".into()));
                    }
                    admitted
                        .require_current()
                        .map_err(|_| PluginError("action unavailable".into()))?;
                    found = true;
                }
                if !found {
                    return Err(PluginError("action unavailable".into()));
                }
                Ok(Some(BoundAction {
                    workflow: &binding.workflow,
                    plugin,
                    resolved: action,
                }))
            }
        }
    }
}

impl noko_session::PluginResolver for WorkflowPluginAdapter<'_> {
    fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
        self.bind(target)?;
        Ok(PluginAction {
            target: target.clone(),
        })
    }
}

impl noko_session::PluginExecutor for WorkflowPluginAdapter<'_> {
    fn execute_for_step<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if let AuthorizedPluginTarget::BuiltIn { canonical_id } = target
            && matches!(
                canonical_id.as_str(),
                "noko/array-gather"
                    | "noko/workflow-create-register-run"
                    | "noko/improve-workflow-apply"
                    | "noko/git-commit"
                    | "noko/git-push"
                    | "noko/git-publish-branch"
            )
        {
            return Box::pin(async move {
                if request.cancel.is_cancelled() {
                    return Err(AdapterError("plugin invocation cancelled".into()));
                }
                self.bind(target)
                    .map_err(|_| AdapterError("plugin unavailable".into()))?;
                self.builtins
                    .execute_for_step(canonical_id.as_str(), request, authored, context)
                    .await
            });
        }
        self.execute_for_workflow(target, request, authored, context.workflow_id)
    }
    fn execute_for_workflow<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a noko_workflow::model::WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if request.cancel.is_cancelled() {
                return Err(AdapterError("plugin invocation cancelled".into()));
            }
            if let AuthorizedPluginTarget::BuiltIn { canonical_id } = target {
                self.bind(target)
                    .map_err(|_| AdapterError("plugin unavailable".into()))?;
                if matches!(
                    canonical_id.as_str(),
                    "noko/chat-persona-memory-read"
                        | "noko/chat-persona-memory-write"
                        | "noko/chat-persona-router"
                        | "noko/chat-reply-worker"
                ) && !self.caller_ceiling.contains(canonical_id.as_str())
                {
                    return Err(AdapterError("persona caller grant required".into()));
                }
                if canonical_id.as_str() == "noko/record-manifest" {
                    return record_manifest::execute(request, authored);
                }
                if canonical_id.as_str() == "noko/utterance-match" {
                    return utterance_match::execute(request, authored);
                }
                if canonical_id.as_str() == "noko/progress-tracker" {
                    return progress_tracker::execute(request, authored);
                }
                if canonical_id.as_str() == "noko/time-signal" {
                    return time_signal::execute(request, authored);
                }
                return self
                    .builtins
                    .execute_for_workflow(canonical_id.as_str(), request, authored, workflow_id)
                    .await;
            }
            self.execute_authored(target, request, authored).await
        })
    }
    fn execute<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_configured(target, request, None)
    }

    fn execute_configured<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        configuration: Option<&'a serde_json::Map<String, serde_json::Value>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_authored(
            target,
            request,
            PluginAuthoredContext {
                version: None,
                config: configuration,
            },
        )
    }

    fn execute_authored<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_internal(target, request, authored, None)
    }
}

impl WorkflowPluginAdapter<'_> {
    fn execute_internal<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        grant_context: Option<(
            &'a noko_workflow::model::WorkflowId,
            &'a dyn WorkflowLaunchPolicy,
        )>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if request.cancel.is_cancelled() {
                return Err(AdapterError("plugin invocation cancelled".into()));
            }
            let bound = self
                .bind(target)
                .map_err(|_| AdapterError("plugin unavailable".into()))?;
            let Some(bound) = bound else {
                let AuthorizedPluginTarget::BuiltIn { canonical_id } = target else {
                    return Err(AdapterError("plugin unavailable".into()));
                };
                if matches!(
                    canonical_id.as_str(),
                    "noko/chat-persona-memory-read"
                        | "noko/chat-persona-memory-write"
                        | "noko/chat-persona-router"
                        | "noko/chat-reply-worker"
                ) && !self.caller_ceiling.contains(canonical_id.as_str())
                {
                    return Err(AdapterError("persona caller grant required".into()));
                }
                if canonical_id.as_str() == "noko/record-manifest" {
                    return record_manifest::execute(request, authored);
                }
                if canonical_id.as_str() == "noko/utterance-match" {
                    return utterance_match::execute(request, authored);
                }
                if canonical_id.as_str() == "noko/progress-tracker" {
                    return progress_tracker::execute(request, authored);
                }
                if canonical_id.as_str() == "noko/time-signal" {
                    return time_signal::execute(request, authored);
                }
                return self
                    .builtins
                    .execute_authored(canonical_id.as_str(), request, authored)
                    .await;
            };
            let AuthorizedPluginTarget::ManifestAction {
                action_name,
                version,
                integrity_digest,
                ..
            } = target
            else {
                return Err(AdapterError("plugin unavailable".into()));
            };
            let projected = self.commands.project(target, request, authored)?;
            let mut options = PluginLaunchOptions::isolated(self.timeout);
            options.arguments = &projected.arguments;
            options.caller_ceiling = self.caller_ceiling.clone();
            let policy = pinned_policy::PinnedLaunchPolicy::new(
                &self.host.app_root,
                self.stores,
                &bound.plugin,
                bound.resolved.pinned_executable(),
                pinned_policy::required_tier(bound.resolved.declared_host_scopes(), false)
                    .map_err(AdapterError)?,
            )
            .map_err(|error| AdapterError(error.to_string()))?;
            let authorize = |path: &std::path::Path| {
                policy
                    .authorize(path)
                    .map(|permit| Box::new(permit) as Box<dyn Send>)
                    .map_err(|_| noko_plugin::launcher::PluginLaunchError::EntryUnavailable)
            };
            let launcher = PluginLauncher::new(
                self.registry,
                self.stores,
                self.admission,
                self.host,
                &authorize,
            );
            let authorized = AuthorizedAction {
                workflow: bound.workflow,
                plugin: &bound.plugin,
                action: action_name,
                version,
                manifest_digest: integrity_digest,
                executable: bound.resolved.pinned_executable(),
                resolved: &bound.resolved,
            };
            if let Some((workflow_id, policy)) = grant_context
                && let Some(grant) = policy.grant(WorkflowLaunchContext {
                    workflow_id,
                    action: &authorized,
                    host: self.host,
                    caller_ceiling: &self.caller_ceiling,
                    timeout: self.timeout,
                })
            {
                options.workflow_paths = grant.workflow_paths;
                options.workflow_session_id = grant.workflow_session_id;
                options.network = grant.network;
            }
            let output = match projected.stdin.as_deref() {
                Some(stdin) => {
                    launcher
                        .run_authorized_action_with_stdin(
                            &authorized,
                            options,
                            stdin,
                            request.cancel.clone(),
                        )
                        .await
                }
                None => {
                    launcher
                        .run_authorized_action(&authorized, options, request.cancel.clone())
                        .await
                }
            }
            .map_err(|err| AdapterError(err.to_string()))?;
            if output.exit_code != 0 || output.signaled || output.truncated {
                return Err(AdapterError("plugin process failed".into()));
            }
            Ok(NodeOutcome {
                output: self.commands.output(target, &output.stdout)?,
            })
        })
    }
}

impl noko_session::PluginResolver for TrustedWorkflowPluginAdapter<'_, '_> {
    fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
        noko_session::PluginResolver::resolve(self.adapter, target)
    }
}

impl noko_session::PluginExecutor for TrustedWorkflowPluginAdapter<'_, '_> {
    fn execute<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        noko_session::PluginExecutor::execute(self.adapter, target, request)
    }

    fn execute_configured<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        configuration: Option<&'a serde_json::Map<String, serde_json::Value>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        noko_session::PluginExecutor::execute_configured(
            self.adapter,
            target,
            request,
            configuration,
        )
    }

    fn execute_authored<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.adapter
            .execute_internal(target, request, authored, None)
    }

    fn execute_for_workflow<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a noko_workflow::model::WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if matches!(target, AuthorizedPluginTarget::BuiltIn { .. }) {
            return noko_session::PluginExecutor::execute_for_workflow(
                self.adapter,
                target,
                request,
                authored,
                workflow_id,
            );
        }
        self.adapter
            .execute_internal(target, request, authored, Some((workflow_id, self.policy)))
    }
}

/// Host-approved workflow launch configuration.
pub mod launch_options;
/// Shared host trust enforcement for plugin actions.
pub mod pinned_policy;

mod collection_checkpoint;
/// Deterministic data operations with host-supplied rendered configuration.
pub mod data;
/// Bound SQLite-backed workflow key-value operations.
pub mod kv;
mod page_state;

/// Host-bound durable routine workflow operations.
pub mod routine;

/// Owner-bound SQLite cache workflow operations.
pub mod cache;
/// Owner-bound workflow memory operations.
pub mod memory;
/// Trusted inbound chat persona routing capability.
pub mod persona_router;

/// Trusted persona memory capability.
pub mod persona_memory;

mod progress_tracker;
mod record_manifest;
mod time_signal;
mod utterance_match;

/// Guarded public-web built-in family.
pub mod public_web;

/// Host-bound public discovery workflow.
pub mod discovery;

/// Trusted per-workflow built-in composition.
pub mod composition;

/// Owned workflow plugin dispatch ports.
pub mod owned;

mod queue;
mod snapshot;

mod owner;
pub use owner::{AuthenticatedOwner, MintKey, OwnerError};
