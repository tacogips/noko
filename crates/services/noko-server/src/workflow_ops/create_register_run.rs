//! Host-only generated workflow registration and nested execution boundary.
use super::{WorkflowOpsGrant, nested};
use noko_plugin::invocation::ScopeSet;
use noko_registry::{mutable::MutableRegistry, service::RegistryService};
use noko_session::{AdapterError, PluginExecutionIdentity};
use noko_workflow::{
    model::{NodeKind, WorkflowDefinition, WorkflowId},
    validate::{NodePayloads, ValidationContext, validate_authored_bytes},
};
use serde_json::Value;
use std::fmt::Write;
use tokio_util::sync::CancellationToken;

#[allow(dead_code)] // Host provisioning remains disabled until its composed test exists.
mod generator;
mod production;
pub use production::CreateHostResources;
pub(crate) use production::{CreatePortContext, create_port};

const ID: &str = "noko/workflow-create-register-run";
const MAX_DEFINITION: usize = 512 * 1024;

/// Host-provisioned generation capability. Its result is still untrusted authored input.
pub(crate) trait Generator: Send + Sync {
    fn generate<'a>(
        &'a self,
        id: &'a str,
        prompt: &'a str,
        backend: &'a str,
        model: &'a str,
        identity: &'a PluginExecutionIdentity,
        cancel: CancellationToken,
    ) -> noko_session::AdapterFuture<'a, Vec<u8>>;
}

pub(super) struct CreateInvocation<'a> {
    pub grant: &'a WorkflowOpsGrant,
    pub ceiling: &'a ScopeSet,
    pub owner: &'a str,
    pub workflow: &'a WorkflowId,
    pub identity: &'a PluginExecutionIdentity,
    pub prompt: &'a str,
    pub backend: &'a str,
    pub model: &'a str,
    pub validation: &'a ValidationContext<'a>,
    pub cancel: CancellationToken,
}

/// Trusted host provisioner for the bounded child execution dependencies.
/// Production leaves this port absent until a confined child driver is available.
pub(crate) trait HostPort: Send + Sync {
    fn resources(&self) -> Resources<'_>;
}

pub(crate) struct Resources<'a> {
    pub service: &'a RegistryService,
    pub registry: &'a MutableRegistry,
    pub generator: &'a dyn Generator,
    pub launcher: nested::NestedWorkflowLauncher<'a>,
    pub validation: ValidationContext<'a>,
}

pub(super) async fn dispatch(
    host: &super::WorkflowOpsExecutor,
    request: &noko_session::PluginExecutionRequest,
    context: noko_session::PluginDispatchContext<'_>,
) -> Result<noko_session::NodeOutcome, AdapterError> {
    super::context_authority::authenticate(host, request, context)?;
    let grant = host.grant.as_ref().ok_or_else(unauthorized)?;
    let policy = grant.create.as_ref().ok_or_else(unauthorized)?;
    let prompt = request
        .input
        .get("prompt")
        .and_then(Value::as_str)
        .ok_or_else(unauthorized)?;
    let backend = request
        .input
        .get("backend")
        .and_then(Value::as_str)
        .ok_or_else(unauthorized)?;
    let model = request
        .input
        .get("model")
        .and_then(Value::as_str)
        .ok_or_else(unauthorized)?;
    if grant.nested_depth_remaining == 0
        || prompt.is_empty()
        || prompt.len() > policy.max_prompt_bytes
        || !policy
            .backend_models
            .contains(&(backend.to_owned(), model.to_owned()))
    {
        return Err(unauthorized());
    }
    let port = host.create_port.as_ref().ok_or_else(unauthorized)?;
    let mut resources = port.resources();
    // The caller owns one cancellation boundary for generation and the child.
    resources.launcher.cancel = request.cancel.clone();
    let output = execute(
        resources.service,
        resources.registry,
        resources.generator,
        &resources.launcher,
        CreateInvocation {
            grant,
            ceiling: &host.ceiling,
            owner: host.owner.as_deref().ok_or_else(unauthorized)?,
            workflow: context.workflow_id,
            identity: context.execution_identity.ok_or_else(unauthorized)?,
            prompt,
            backend,
            model,
            validation: &resources.validation,
            cancel: request.cancel.clone(),
        },
    )
    .await?;
    Ok(noko_session::NodeOutcome { output })
}

fn failure() -> AdapterError {
    AdapterError("workflow creation failed".into())
}
fn unauthorized() -> AdapterError {
    AdapterError("workflow operation unauthorized".into())
}
fn hash(bytes: &[u8]) -> String {
    let mut result = String::new();
    for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
        let _ = write!(result, "{byte:02x}");
    }
    result
}

/// A dedicated handler; it is deliberately not wired into the default production dispatcher.
pub(super) async fn execute(
    service: &RegistryService,
    registry: &MutableRegistry,
    generator: &dyn Generator,
    launcher: &nested::NestedWorkflowLauncher<'_>,
    call: CreateInvocation<'_>,
) -> Result<Value, AdapterError> {
    let policy = call.grant.create.as_ref().ok_or_else(unauthorized)?;
    if call.owner != call.grant.owner
        || call.workflow != &call.grant.workflow_id
        || !call.grant.allowed.contains(ID)
        || !call.ceiling.contains(ID)
        || call.grant.nested_depth_remaining == 0
        || !policy
            .backend_models
            .contains(&(call.backend.to_owned(), call.model.to_owned()))
        || call.prompt.is_empty()
        || call.prompt.len() > policy.max_prompt_bytes
    {
        return Err(unauthorized());
    }
    launcher.authenticate(call.owner, call.workflow, call.identity)?;
    if launcher.backend != call.backend || launcher.model != call.model {
        return Err(unauthorized());
    }
    let slug: String = call
        .prompt
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == ' ' || *c == '-')
        .take(32)
        .map(|c| {
            if c == ' ' {
                '-'
            } else {
                c.to_ascii_lowercase()
            }
        })
        .collect();
    let slug = slug.trim_matches('-');
    let digest =
        hash(&serde_json::to_vec(&(call.prompt, call.backend, call.model)).map_err(|_| failure())?);
    let id = format!(
        "{}-{}-{}",
        policy.id_prefix,
        if slug.is_empty() { "workflow" } else { slug },
        &digest[..12]
    );
    let workflow_id = WorkflowId::new(&id).map_err(|_| failure())?;
    let bytes = generator
        .generate(
            &id,
            call.prompt,
            call.backend,
            call.model,
            call.identity,
            call.cancel.clone(),
        )
        .await?;
    if call.cancel.is_cancelled() {
        return Err(failure());
    }
    if bytes.len() > MAX_DEFINITION {
        return Err(failure());
    }
    let authored = validate_authored_bytes(&bytes).map_err(|_| failure())?;
    // Only a host-authorized agent is supported by this initial scaffold. No registry,
    // plugin, command, container or recursive operation may be smuggled in.
    if authored.id != workflow_id
        || authored.nodes.len() != 1
        || !authored.node_registry.is_empty()
        || !matches!(&authored.nodes[0].kind, NodeKind::Agent(agent) if agent.attributes.is_empty())
    {
        return Err(failure());
    }
    let definition = WorkflowDefinition::materialize(authored).map_err(|_| failure())?;
    let payloads = NodePayloads::new();
    launcher.prepare(definition, &payloads, call.validation)?;
    let revision = hash(&bytes);
    let active = |_: &str| true;
    match service.register_inline(&bytes, None, &active) {
        Ok(_) => {}
        Err(_) => {
            let existing = registry.open(&id, &active).map_err(|_| failure())?;
            if existing.definition_revision != revision {
                return Err(AdapterError("workflow registration conflict".into()));
            }
        }
    }
    let opened = registry.open(&id, &active).map_err(|_| failure())?;
    if opened.definition_revision != revision {
        return Err(AdapterError("workflow registration conflict".into()));
    }
    let pinned = registry
        .open_pinned_for_execution(
            &opened.origin_id,
            &opened.mutable_registry_digest,
            &revision,
            &active,
        )
        .map_err(|_| failure())?;
    let child_grant = call.grant.child(workflow_id).ok_or_else(unauthorized)?;
    let receipt = launcher
        .run(
            pinned,
            child_grant,
            call.workflow,
            call.identity,
            call.validation,
        )
        .await?;
    Ok(
        serde_json::json!({"generatedWorkflowId":id,"generatedRevision":revision,"generatedOriginId":opened.origin_id,"generatedReceipt":receipt}),
    )
}

#[cfg(all(test, unix))]
#[path = "create_register_run_tests.rs"]
mod tests;
