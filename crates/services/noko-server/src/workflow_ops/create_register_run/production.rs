//! Explicit host resources for the create operation and confined child route.
use super::{HostPort, Resources, generator::NativeGenerator};
use crate::workflow_ops::{
    WorkflowOpsGrant,
    nested::{ChildDriverFactory, NestedWorkflowLauncher},
};
use noko_adapter::{NativeAdapter, NativeHostConfig, NativeLifecycle};
use noko_graphql::execution::ExecutionRejection;
use noko_plugin::invocation::ScopeSet;
use noko_registry::{mutable::MutableRegistry, service::RegistryService};
use noko_runner::{
    dispatch::{BackendEventReceipt, ObservedBackendEvent},
    runner::{
        WorkflowRunner,
        dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::StagedStepOutput,
    },
};
use noko_session::{
    AdapterError, AdapterFuture, NodePayload, SessionSnapshot, StepExecution, ToolPolicy,
    ToolPolicyPreset,
};
use noko_store_sqlite::SqliteStore;
use noko_workflow::{
    model::{StepId, WorkflowId},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow, ValidationContext},
};
use std::{fmt, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

/// Resources selected by the owner, independently of authored workflow data.
pub struct CreateHostResources {
    pub owner: String,
    pub origin: String,
    pub workflow: WorkflowId,
    pub backend: String,
    pub model: String,
    pub registry: MutableRegistry,
    pub service: Arc<RegistryService>,
    pub generator: Arc<dyn Fn() -> NativeHostConfig + Send + Sync>,
    pub child: Arc<dyn Fn() -> NativeHostConfig + Send + Sync>,
    pub timeout: Duration,
    pub max_steps: u64,
    /// Shared across all create invocations using these resources.
    pub lock: Arc<tokio::sync::Mutex<()>>,
}
impl fmt::Debug for CreateHostResources {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CreateHostResources")
            .finish_non_exhaustive()
    }
}
fn rejected() -> ExecutionRejection {
    ExecutionRejection {
        code: "INVALID_EXECUTION".into(),
        message: "Trusted built-in configuration unavailable".into(),
    }
}
fn failure() -> AdapterError {
    AdapterError("nested workflow execution failed".into())
}

pub(super) fn confined(config: &NativeHostConfig) -> bool {
    use noko_sandbox::{SandboxBackend, SandboxIpcProfile};
    config.policy.backend != SandboxBackend::Container
        && config.policy.ipc == SandboxIpcProfile::GeneralCommand
        && config.policy.write_paths.is_empty()
        && config.weight != 0
        && !config.timeout.is_zero()
        && config.timeout <= Duration::from_secs(300)
}

pub(crate) struct CreatePortContext<'a> {
    pub grant: Option<&'a WorkflowOpsGrant>,
    pub ceiling: &'a ScopeSet,
    pub owner: Option<&'a str>,
    pub origin: &'a str,
    pub catalog_origin: Option<&'a String>,
    pub workflow: &'a WorkflowId,
    pub catalog: Option<&'a Arc<noko_registry::catalog::Catalog>>,
    pub store: Arc<SqliteStore>,
    pub clock: Arc<dyn noko_clock::Clock>,
}
pub(crate) fn create_port(
    context: CreatePortContext<'_>,
) -> Result<Option<Arc<dyn HostPort>>, ExecutionRejection> {
    let CreatePortContext {
        grant,
        ceiling,
        owner,
        origin,
        catalog_origin,
        workflow,
        catalog,
        store,
        clock,
    } = context;
    let Some(grant) = grant else { return Ok(None) };
    let Some(policy) = grant.create.as_ref() else {
        return Ok(None);
    };
    let Some(resources) = policy.host.as_ref() else {
        return Ok(None);
    };
    if owner != Some(resources.owner.as_str())
        || grant.owner != resources.owner
        || &resources.workflow != workflow
        || &grant.workflow_id != workflow
        || origin != resources.origin
        || catalog_origin.map(String::as_str) != Some(origin)
        || grant.pinned.as_ref().is_none_or(|p| p.origin_id != origin)
        || !grant.allowed.contains("noko/workflow-create-register-run")
        || !ceiling.contains("noko/workflow-create-register-run")
        || catalog
            .is_none_or(|catalog| !resources.service.uses_catalog(&resources.registry, catalog))
        || !policy
            .backend_models
            .contains(&(resources.backend.clone(), resources.model.clone()))
        || resources.timeout.is_zero()
        || resources.timeout > Duration::from_secs(300)
        || resources.max_steps == 0
        || resources.max_steps > 100
    {
        return Err(rejected());
    }
    let generator = NativeGenerator {
        backend: resources.backend.clone(),
        model: resources.model.clone(),
        config: resources.generator.clone(),
    };
    Ok(Some(Arc::new(Port {
        resources: resources.clone(),
        generator,
        store,
        clock,
        runner: WorkflowRunner::default(),
        plugins: PluginCatalog::default(),
    })))
}
struct Port {
    resources: Arc<CreateHostResources>,
    generator: NativeGenerator,
    store: Arc<SqliteStore>,
    clock: Arc<dyn noko_clock::Clock>,
    runner: WorkflowRunner,
    plugins: PluginCatalog,
}
impl HostPort for Port {
    fn resources(&self) -> Resources<'_> {
        Resources {
            service: &self.resources.service,
            registry: &self.resources.registry,
            generator: &self.generator,
            launcher: NestedWorkflowLauncher {
                store: &self.store,
                runner: &self.runner,
                driver_factory: self,
                backend: &self.resources.backend,
                model: &self.resources.model,
                timeout: self.resources.timeout,
                clock: self.clock.clone(),
                lock: &self.resources.lock,
                cancel: CancellationToken::new(),
                max_steps: self.resources.max_steps,
            },
            validation: ValidationContext {
                catalog: &self.plugins,
                actions: &[],
            },
        }
    }
}
struct Receipt;
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}
struct Output;
impl MonitoredOutput for Output {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: serde_json::Value,
    ) -> Result<StagedStepOutput, String> {
        if output.get("exitCode").and_then(serde_json::Value::as_i64) != Some(0)
            || output.get("truncated").and_then(serde_json::Value::as_bool) != Some(false)
        {
            return Err("native child failed".into());
        }
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: serde_json::Value::Null,
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}
impl ChildDriverFactory for Port {
    fn build(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        deadline: chrono::DateTime<chrono::Utc>,
        teardown_timeout: Duration,
    ) -> Result<MonitoredDriver, AdapterError> {
        if workflow.steps.len() != 1 || !payloads.is_empty() {
            return Err(failure());
        }
        let mut config = (self.resources.child)();
        if !confined(&config) || config.timeout > self.resources.timeout {
            return Err(failure());
        }
        config.lifecycle = Arc::new(NativeLifecycle::default());
        config
            .lifecycle
            .enable_execution_state(config.host.state_dir.clone());
        let node = workflow.steps[0].step.node_id.clone();
        let route = MonitoredConfig {
            kind: MonitoredKind::Agent {
                adapter: Arc::new(NativeAdapter::new(config)),
                force_read_only: true,
            },
            payload: NodePayload {
                input: serde_json::Value::Null,
                tool_policy: ToolPolicy {
                    preset: ToolPolicyPreset::ReadOnly,
                },
            },
            stall: noko_workflow::model::policy::resolve_stall_recovery(None, None, None, None),
            deadline: Some(deadline),
            teardown_timeout,
        };
        Ok(MonitoredDriver {
            nodes: [(node, route)].into(),
            clock: self.clock.clone(),
            receipt: Arc::new(Receipt),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::new(Output),
        })
    }
}
