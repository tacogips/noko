#![forbid(unsafe_code)]

//! Trusted server composition for workflow-bound built-in capabilities.
use noko_adapter::command_result::{CommandLifecycle, CommandResultHost};
use noko_adapter::workflow_plugin::{
    WorkflowBinding, WorkflowCommand, composition::OwnedBuiltinHost, data::DataConfigProvider,
    discovery::DiscoveryCredentials, owned::OwnedWorkflowPluginAdapter,
};
use noko_clock::Clock;
use noko_graphql::execution::{
    BuiltinDispatchFactory, BuiltinDispatchHost, DirectDriverRegistration, ExecutionFactory,
    ExecutionRejection, NativeDispatchFactory, NativeHost, SqliteExecutionProvider,
};
use noko_memory::store::records::RecordQueryLimits;
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    registry::PluginStore,
};
use noko_publicweb::{
    browser::{BrowserBridge, GuardedFetch},
    discovery::providers::Provider,
};
use noko_store_sqlite::SqliteStore;
use noko_workflow::{model::WorkflowId, validate::ValidatedWorkflow};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

mod chat_reply;
mod compose;
mod decision_host;
pub use compose::{HostRoutineAuthority, host_routine_activator};
mod git_commit;
mod home_assistant;
pub(crate) mod inline_catalog;
mod local_git;
mod local_host;
mod media;
mod media_projection;
mod native_host;
pub mod openrouter_decisions_binding;
mod persona;
mod persona_router;
pub mod sdk_worker;
mod serving;
mod speech;
mod speech_binding;
pub mod typesafe_binding;
pub use chat_reply::{ChatReplyAuthority, OutboundConnector, OutboundMessage, OutboundResult};
pub use git_commit::GitCommitGrant;
pub use home_assistant::HomeAssistantGrant;
pub use inline_catalog::{
    InlineCatalogFactory, InlineDispatchPorts, InstanceCatalogFactory, TrustedInstanceProvider,
    official_web_collect_action,
};
pub use local_git::{LocalGitError, LocalGitGrant, LocalGitRequest};
pub use local_host::*;
pub use media::{
    AppleTtsConfig, CommandTtsConfig, MediaArtifactReference, MediaGrant, MediaProviderGrant,
    MediaToolGrant, MediaToolsConfig,
};
pub use media_projection::MediaArtifactProjector;
#[cfg(target_os = "linux")]
pub use native_host::LinuxNodeBroker;
pub use native_host::{NativeNodeKey, ServerNativeHost};
pub use persona::PersonaMemoryAuthority;
pub use persona_router::PersonaRouterAuthority;
pub use serving::{CatalogServeError, serve_catalog, serve_catalog_with_work};
pub use speech::{SpeechArtifactProjector, SpeechArtifactReference, SpeechGrant};

mod grants;
pub use grants::{CommandGrant, CommandPorts, GitTransportGrant, WorkflowGrants};

/// Host-supplied ports and configuration. None of these are derived from workflow input.
pub struct BuiltinPorts<F, B> {
    pub root: PathBuf,
    pub grants: BTreeMap<(String, WorkflowId), WorkflowGrants>,
    pub command: Option<CommandPorts>,
    pub data_config: Arc<dyn DataConfigProvider>,
    pub store: Arc<SqliteStore>,
    pub clock: Arc<dyn Clock>,
    pub fetcher: F,
    pub browser: B,
    pub discovery_providers: Vec<Provider>,
    pub discovery_credentials: Option<Arc<dyn DiscoveryCredentials + Send>>,
    pub web_timeout_ceiling: Duration,
    pub stores: Vec<Arc<PluginStore>>,
    pub admission: Arc<dyn Fn() -> Result<PluginAdmission, ExecutionRejection> + Send + Sync>,
    pub launch: Arc<dyn Fn() -> PluginLaunchHost + Send + Sync>,
    pub bindings: Arc<dyn Fn() -> Vec<WorkflowBinding> + Send + Sync>,
    pub commands: Arc<dyn WorkflowCommand>,
    pub registry: PluginInvocationRegistry,
    pub timeout: Duration,
    /// Host-controlled SDK transport and loopback policy.
    pub sdk_transport: Arc<dyn noko_ai_agents::driver::httpturn::StreamingHttpTransport>,
    pub sdk_allow_loopback_http: bool,
}

/// Production host, anchored in an existing owner-private application root.
pub struct ServerBuiltinHost<F, B> {
    ports: BuiltinPorts<F, B>,
    catalog_origins: Option<BTreeMap<WorkflowId, String>>,
    workflow_catalog: Option<Arc<noko_registry::catalog::Catalog>>,
    apply_preflight: Option<(Arc<dyn ExecutionFactory>, BTreeMap<WorkflowId, String>)>,
}
impl<F, B> ServerBuiltinHost<F, B> {
    pub fn new(mut ports: BuiltinPorts<F, B>) -> Result<Self, ExecutionRejection> {
        let canonical = ports.root.canonicalize().map_err(|_| invalid())?;
        if canonical != ports.root || canonical == Path::new("/") {
            return Err(invalid());
        }
        crate::configuration::ConfigurationStore::open(&canonical).map_err(|_| invalid())?;
        ports.root = canonical;
        Ok(Self {
            ports,
            catalog_origins: None,
            workflow_catalog: None,
            apply_preflight: None,
        })
    }
}
fn invalid() -> ExecutionRejection {
    ExecutionRejection {
        code: "INVALID_EXECUTION".into(),
        message: "Trusted built-in configuration unavailable".into(),
    }
}
fn media_input_node(
    definition: &noko_workflow::model::WorkflowDefinition,
    node_id: &noko_workflow::model::NodeId,
) -> bool {
    let authored = definition.authored();
    let Some(node) = authored
        .nodes
        .iter()
        .chain(&authored.node_registry)
        .find(|node| &node.id == node_id)
    else {
        return false;
    };
    let plugin = match &node.kind {
        noko_workflow::model::NodeKind::Plugin(plugin) => Some(plugin),
        noko_workflow::model::NodeKind::Registry(registry) => registry.plugin.as_ref(),
        _ => None,
    };
    definition
        .steps()
        .iter()
        .any(|step| &step.node_id == node_id)
        && plugin.is_some_and(|plugin| {
            matches!(
                plugin.plugin_id.as_str(),
                "noko/audio-segments" | "noko/video-frames"
            )
        })
}

#[cfg(test)]
mod artifact_node_tests {
    use super::*;
    #[test]
    fn attachment_recipient_must_be_a_bound_media_node() {
        let authored = serde_json::from_value(serde_json::json!({
            "id":"fixture", "nodes":[
                {"id":"video","kind":"plugin","pluginId":"noko/video-frames","version":"1"},
                {"id":"other","kind":"plugin","pluginId":"noko/json-compose","version":"1"},
                {"id":"unused","kind":"plugin","pluginId":"noko/video-frames","version":"1"}
            ], "steps":[{"id":"run","nodeId":"video"},{"id":"other-step","nodeId":"other"}]
        }))
        .unwrap();
        let definition = noko_workflow::model::WorkflowDefinition::materialize(authored).unwrap();
        assert!(media_input_node(
            &definition,
            &noko_workflow::model::NodeId::new("video").unwrap()
        ));
        for id in ["other", "unused", "missing"] {
            assert!(!media_input_node(
                &definition,
                &noko_workflow::model::NodeId::new(id).unwrap()
            ));
        }
    }
}

impl<F, B> BuiltinDispatchHost for ServerBuiltinHost<F, B>
where
    F: GuardedFetch + Clone + Send + Sync + 'static,
    B: BrowserBridge + Clone + Send + Sync + 'static,
{
    fn artifact_binding(
        &self,
        workflow: &noko_graphql::execution::TrustedWorkflow,
    ) -> Result<Option<serde_json::Value>, ExecutionRejection> {
        use noko_session::AttachmentProjector;
        let id = &workflow.definition.authored().id;
        let mut matches = self.ports.grants.iter().filter(|((_, key), _)| key == id);
        let Some(((origin, _), grants)) = matches.next() else {
            return Ok(None);
        };
        if matches.next().is_some() {
            return Err(invalid());
        }
        let Some(grant) = &grants.media else {
            return Ok(None);
        };
        if grant.artifacts.is_empty() {
            return Ok(None);
        }
        if self
            .catalog_origins
            .as_ref()
            .and_then(|origins| origins.get(id))
            != Some(origin)
            || !grant.valid()
        {
            return Err(invalid());
        }
        for (node_id, references) in &grant.artifacts {
            if references.is_empty() || !media_input_node(&workflow.definition, node_id) {
                return Err(invalid());
            }
        }
        let references = grant
            .artifacts
            .values()
            .flatten()
            .map(serde_json::to_value)
            .collect::<Result<Vec<_>, _>>()
            .map_err(|_| invalid())?;
        let projector = media_projection::MediaArtifactProjector {
            root: grant.output_root.clone(),
            max_input_bytes: grant.max_input_bytes,
            pinned_root: Arc::new(
                noko_fsafe::Root::open(&grant.output_root, true, None).map_err(|_| invalid())?,
            ),
            references: references.clone(),
        };
        for reference in references {
            projector
                .project(&noko_session::Attachment { value: reference })
                .map_err(|_| invalid())?;
        }
        serde_json::to_value(&grant.artifacts)
            .map(Some)
            .map_err(|_| invalid())
    }

    fn bind_speech_attachments(
        &self,
        workflow: &ValidatedWorkflow,
        driver: &mut noko_runner::dispatch::driver::DispatchDriver,
    ) -> Result<(), ExecutionRejection> {
        self.attach_speech(workflow, driver)
    }

    fn speech_projector(
        &self,
        workflow: &ValidatedWorkflow,
    ) -> Result<Option<Arc<dyn noko_session::AttachmentProjector + Send + Sync>>, ExecutionRejection>
    {
        self.project_speech(workflow)
    }

    fn media_projector(
        &self,
        workflow: &ValidatedWorkflow,
    ) -> Result<Option<Arc<dyn noko_session::AttachmentProjector + Send + Sync>>, ExecutionRejection>
    {
        let id = &workflow.definition.authored().id;
        let mut matches = self
            .ports
            .grants
            .iter()
            .filter(|((_, workflow_id), _)| workflow_id == id);
        let ((origin, _), grants) = matches.next().ok_or_else(invalid)?;
        if matches.next().is_some() {
            return Err(invalid());
        }
        let Some(grant) = &grants.media else {
            return Ok(None);
        };
        if self
            .catalog_origins
            .as_ref()
            .and_then(|origins| origins.get(id))
            != Some(origin)
            || !grant.valid()
        {
            return Err(invalid());
        }
        let references = grant
            .artifacts
            .values()
            .flatten()
            .map(serde_json::to_value)
            .collect::<Result<Vec<_>, _>>()
            .map_err(|_| invalid())?;
        Ok(Some(Arc::new(media_projection::MediaArtifactProjector {
            root: grant.output_root.clone(),
            max_input_bytes: grant.max_input_bytes,
            pinned_root: Arc::new(
                noko_fsafe::Root::open(&grant.output_root, true, None).map_err(|_| invalid())?,
            ),
            references,
        })))
    }
    fn bind_media_attachments(
        &self,
        workflow: &ValidatedWorkflow,
        driver: &mut noko_runner::dispatch::driver::DispatchDriver,
    ) -> Result<(), ExecutionRejection> {
        use noko_runner::dispatch::driver::DispatchNode;
        use noko_workflow::plugin::AuthorizedPluginTarget;
        let id = &workflow.definition.authored().id;
        let grant = self
            .ports
            .grants
            .iter()
            .find(|((_, workflow_id), _)| workflow_id == id)
            .and_then(|(_, grants)| grants.media.as_ref())
            .ok_or_else(invalid)?;
        let mut bound = BTreeSet::new();
        for step in &workflow.steps {
            if !matches!(&step.plugin_target, Some(AuthorizedPluginTarget::BuiltIn { canonical_id }) if matches!(canonical_id.as_str(), "noko/audio-segments" | "noko/video-frames"))
            {
                continue;
            }
            if !bound.insert(&step.step.node_id) {
                continue;
            }
            let Some(DispatchNode::Plugin { attachments, .. }) =
                driver.nodes.get_mut(&step.step.node_id)
            else {
                return Err(invalid());
            };
            if !attachments.is_empty() {
                return Err(invalid());
            }
            if let Some(references) = grant.artifacts.get(&step.step.node_id) {
                *attachments = references
                    .iter()
                    .map(|reference| {
                        serde_json::to_value(reference)
                            .map(|value| noko_session::Attachment { value })
                            .map_err(|_| invalid())
                    })
                    .collect::<Result<_, _>>()?;
            }
        }
        Ok(())
    }
    fn gather_identity(&self, workflow: &ValidatedWorkflow, owner: &str) -> Option<String> {
        let source = workflow.definition.source_pin()?;
        let id = &workflow.definition.authored().id;
        if owner.is_empty() || self.catalog_origins.as_ref()?.get(id)? != &source.origin_id {
            return None;
        }
        let grant = self
            .ports
            .grants
            .get(&(source.origin_id.clone(), id.clone()))?;
        if !grant.caller_ceiling.contains("noko/array-gather") {
            return None;
        }
        Some(format!(
            "catalog-gather:{}:{}:{}:{}",
            source.origin_id,
            source.mutable_registry_digest,
            source.definition_revision,
            id.as_str()
        ))
    }

    fn bind(
        &self,
        workflow: &ValidatedWorkflow,
    ) -> Result<OwnedWorkflowPluginAdapter, ExecutionRejection> {
        self.bind_persona(workflow, None)
    }
    fn bind_for_owner(
        &self,
        workflow: &ValidatedWorkflow,
        owner: &noko_adapter::workflow_plugin::AuthenticatedOwner,
    ) -> Result<OwnedWorkflowPluginAdapter, ExecutionRejection> {
        self.bind_persona(workflow, Some(owner))
    }
    fn bind_for_inbound(
        &self,
        workflow: &ValidatedWorkflow,
        owner: &noko_adapter::workflow_plugin::AuthenticatedOwner,
        event: &noko_graphql::execution::TrustedInboundEvent,
        session: &noko_session::SessionId,
    ) -> Result<OwnedWorkflowPluginAdapter, ExecutionRejection> {
        let mut adapter = self.bind_persona(workflow, Some(owner))?;
        let id = &workflow.definition.authored().id;
        let mut matches = self
            .ports
            .grants
            .iter()
            .filter(|((_, workflow_id), _)| workflow_id == id);
        let ((origin, _), grants) = matches.next().ok_or_else(invalid)?;
        if matches.next().is_some() {
            return Err(invalid());
        }
        if grants.persona_memory.is_some() || grants.persona_router.is_some() {
            adapter.builtins = persona_router::bind(
                grants.persona_router.as_ref(),
                event,
                owner.as_str(),
                origin,
                self.catalog_origins
                    .as_ref()
                    .and_then(|origins| origins.get(id)),
                id,
                adapter.builtins,
            )?;
        }
        if let Some(grant) = grants.chat_reply.as_ref() {
            adapter.builtins = chat_reply::bind(
                grant,
                event,
                owner.as_str(),
                origin,
                id,
                adapter.builtins,
                (self.ports.store.clone(), session),
            )?;
        }
        Ok(adapter)
    }
}

/// Compose the real SQLite execution provider with native and built-in dispatch.
pub fn execution_provider(
    store: Arc<SqliteStore>,
    base: Arc<dyn ExecutionFactory>,
    native: Arc<dyn NativeHost>,
    builtin: Arc<dyn BuiltinDispatchHost>,
    clock: Arc<dyn Clock>,
    local_routes: bool,
) -> SqliteExecutionProvider {
    let factory = composed_factory(base, native, builtin);
    let provider = SqliteExecutionProvider::new(store, factory, clock);
    if local_routes {
        provider.with_local_routes()
    } else {
        provider
    }
}

fn composed_factory(
    base: Arc<dyn ExecutionFactory>,
    native: Arc<dyn NativeHost>,
    builtin: Arc<dyn BuiltinDispatchHost>,
) -> Arc<dyn ExecutionFactory> {
    Arc::new(BuiltinDispatchFactory::new(
        Arc::new(NativeDispatchFactory::new(base, native)),
        builtin,
    ))
}

/// Bind a catalog factory to the matching host grants and native capabilities.
pub fn catalog_execution_factory<F, B>(
    factory: Arc<InlineCatalogFactory>,
    native: Arc<dyn NativeHost>,
    ports: BuiltinPorts<F, B>,
) -> Result<Arc<dyn ExecutionFactory>, ExecutionRejection>
where
    F: GuardedFetch + Clone + Send + Sync + 'static,
    B: BrowserBridge + Clone + Send + Sync + 'static,
{
    catalog_execution_factory_with_instances(factory, native, ports, None)
}

/// Bind optional host-owned instance resolution to catalog-backed execution.
pub fn catalog_execution_factory_with_instances<F, B>(
    factory: Arc<InlineCatalogFactory>,
    native: Arc<dyn NativeHost>,
    ports: BuiltinPorts<F, B>,
    instances: Option<Arc<dyn TrustedInstanceProvider>>,
) -> Result<Arc<dyn ExecutionFactory>, ExecutionRejection>
where
    F: GuardedFetch + Clone + Send + Sync + 'static,
    B: BrowserBridge + Clone + Send + Sync + 'static,
{
    for (origin, id) in factory.selectors.values() {
        if factory
            .selectors
            .values()
            .any(|(other, other_id)| other_id == id && other != origin)
            || ports
                .grants
                .keys()
                .any(|(other, other_id)| other_id == id && other != origin)
        {
            return Err(invalid());
        }
    }
    let base: Arc<dyn ExecutionFactory> = match instances {
        Some(instances) => Arc::new(InstanceCatalogFactory {
            base: factory.clone(),
            instances,
        }),
        None => factory.clone(),
    };
    let policy = Arc::new(inline_catalog::CatalogPluginPolicy {
        base,
        stores: ports.stores.clone(),
        admission: ports.admission.clone(),
    });
    let mut host = ServerBuiltinHost::new(ports)?;
    host.workflow_catalog = Some(factory.catalog.clone());
    host.apply_preflight = Some((
        policy.clone(),
        factory
            .selectors
            .iter()
            .map(|(name, (_, id))| (id.clone(), name.clone()))
            .collect(),
    ));
    host.catalog_origins = Some(
        factory
            .selectors
            .values()
            .map(|(origin, id)| (id.clone(), origin.clone()))
            .collect(),
    );
    Ok(composed_factory(policy, native, Arc::new(host)))
}

/// Controls for catalog-backed execution.
#[derive(Default)]
pub struct ProviderControls {
    pub local_routes: bool,
    pub locks: Option<Arc<noko_graphql::execution::SessionExecutionLockRegistry>>,
    pub direct_driver: Option<DirectDriverRegistration>,
}

/// Construct a catalog execution provider with optional host controls.
pub fn catalog_provider<F, B>(
    factory: Arc<InlineCatalogFactory>,
    native: Arc<dyn NativeHost>,
    ports: BuiltinPorts<F, B>,
    controls: ProviderControls,
) -> Result<(Arc<SqliteExecutionProvider>, Arc<dyn ExecutionFactory>), ExecutionRejection>
where
    F: GuardedFetch + Clone + Send + Sync + 'static,
    B: BrowserBridge + Clone + Send + Sync + 'static,
{
    let store = ports.store.clone();
    let clock = ports.clock.clone();
    let composed = catalog_execution_factory(factory, native, ports)?;
    let mut provider = SqliteExecutionProvider::new(store, composed.clone(), clock);
    if controls.local_routes {
        provider = provider.with_local_routes();
    }
    if let Some(locks) = controls.locks {
        provider = provider.with_execution_locks(locks);
    }
    if let Some(driver) = controls.direct_driver {
        provider = provider.with_direct_driver(driver);
    }
    Ok((Arc::new(provider), composed))
}

/// Install the composed execution provider into the selected server profile.
#[must_use]
pub fn http_application(
    profile: noko_graphql::HostSurfaceProfile,
    mut providers: noko_graphql::GraphqlProviderBundle,
    execution: SqliteExecutionProvider,
    restricted_machine: bool,
    admission: crate::ServerAdmission,
    principals: Arc<dyn crate::PrincipalSources>,
    identity: crate::ServerIdentity,
) -> crate::HttpApplication {
    providers.execution = Arc::new(execution);
    let schema =
        noko_graphql::GraphqlSchema::with_full_providers(profile, providers, restricted_machine);
    crate::HttpApplication::new(admission, Arc::new(schema), principals, identity)
}

/// Trusted ports used by the catalog-backed HTTP server entrypoint.
pub struct InlineServerPorts<F, B> {
    pub profile: noko_graphql::HostSurfaceProfile,
    pub providers: noko_graphql::GraphqlProviderBundle,
    pub factory: Arc<InlineCatalogFactory>,
    pub native: Arc<ServerNativeHost>,
    pub builtins: BuiltinPorts<F, B>,
    pub restricted_machine: bool,
    pub admission: crate::ServerAdmission,
    pub principals: Arc<dyn crate::PrincipalSources>,
    pub identity: crate::ServerIdentity,
}

type CatalogExecutionParts = (
    crate::HttpApplication,
    Arc<SqliteExecutionProvider>,
    Arc<dyn ExecutionFactory>,
);

impl crate::HttpApplication {
    /// Construct inline execution with an explicitly host-registered direct driver.
    pub fn with_inline_builtin_direct_execution<F, B>(
        ports: InlineServerPorts<F, B>,
        registration: DirectDriverRegistration,
    ) -> Result<Self, ExecutionRejection>
    where
        F: GuardedFetch + Clone + Send + Sync + 'static,
        B: BrowserBridge + Clone + Send + Sync + 'static,
    {
        Self::inline_builtin_execution(
            ports,
            ProviderControls {
                direct_driver: Some(registration),
                ..ProviderControls::default()
            },
        )
        .map(|(app, _, _)| app)
    }

    /// Construct the HTTP application with trusted, inline catalog execution.
    /// The supplied output port owns route publication; automatic local routes
    /// are disabled so that local and placed nodes can coexist.
    pub fn with_inline_builtin_execution<F, B>(
        ports: InlineServerPorts<F, B>,
    ) -> Result<Self, ExecutionRejection>
    where
        F: GuardedFetch + Clone + Send + Sync + 'static,
        B: BrowserBridge + Clone + Send + Sync + 'static,
    {
        Self::inline_builtin_execution(ports, ProviderControls::default()).map(|(app, _, _)| app)
    }

    fn inline_builtin_execution<F, B>(
        ports: InlineServerPorts<F, B>,
        controls: ProviderControls,
    ) -> Result<CatalogExecutionParts, ExecutionRejection>
    where
        F: GuardedFetch + Clone + Send + Sync + 'static,
        B: BrowserBridge + Clone + Send + Sync + 'static,
    {
        let (execution, factory) =
            catalog_provider(ports.factory, ports.native, ports.builtins, controls)?;
        let mut providers = ports.providers;
        providers.execution = execution.clone();
        let schema = noko_graphql::GraphqlSchema::with_full_providers(
            ports.profile,
            providers,
            ports.restricted_machine,
        );
        let app = crate::HttpApplication::new(
            ports.admission,
            Arc::new(schema),
            ports.principals,
            ports.identity,
        );
        Ok((app, execution, factory))
    }
}

/// Trusted native inputs for the production catalog-backed listener.
/// Each binding is scoped to its authored workflow and node.
pub struct NativeServerConfig {
    pub nodes: BTreeMap<NativeNodeKey, noko_adapter::NativeHostConfig>,
    pub inventory: noko_sandbox::ContainerInventory,
    pub default_container: noko_sandbox::DefaultContainerOverrides,
    /// Exact per-node broker authority; each execution requires a fresh provision.
    #[cfg(target_os = "linux")]
    pub linux_brokers: BTreeMap<NativeNodeKey, Arc<LinuxNodeBroker>>,
}

/// Production listener composition: all authority is supplied by the host.
pub struct CatalogServerPorts<F, B> {
    pub profile: noko_graphql::HostSurfaceProfile,
    pub providers: noko_graphql::GraphqlProviderBundle,
    pub factory: Arc<InlineCatalogFactory>,
    pub native: NativeServerConfig,
    pub builtins: BuiltinPorts<F, B>,
    pub restricted_machine: bool,
    pub admission: crate::ServerAdmission,
    pub principals: Arc<dyn crate::PrincipalSources>,
    pub identity: crate::ServerIdentity,
}

impl crate::HttpApplication {
    /// Construct the production catalog application from trusted host configuration.
    pub fn with_catalog_execution<F, B>(
        ports: CatalogServerPorts<F, B>,
    ) -> Result<Self, ExecutionRejection>
    where
        F: GuardedFetch + Clone + Send + Sync + 'static,
        B: BrowserBridge + Clone + Send + Sync + 'static,
    {
        Self::with_catalog_execution_control(ports).map(|(app, _)| app)
    }

    /// Compose the catalog application and retain its owner-control provider.
    pub fn with_catalog_execution_control<F, B>(
        ports: CatalogServerPorts<F, B>,
    ) -> Result<(Self, Arc<SqliteExecutionProvider>), ExecutionRejection>
    where
        F: GuardedFetch + Clone + Send + Sync + 'static,
        B: BrowserBridge + Clone + Send + Sync + 'static,
    {
        Self::with_catalog_execution_controls(ports, ProviderControls::default())
    }

    /// Compose catalog execution with host-provided controls.
    pub fn with_catalog_execution_controls<F, B>(
        ports: CatalogServerPorts<F, B>,
        controls: ProviderControls,
    ) -> Result<(Self, Arc<SqliteExecutionProvider>), ExecutionRejection>
    where
        F: GuardedFetch + Clone + Send + Sync + 'static,
        B: BrowserBridge + Clone + Send + Sync + 'static,
    {
        Self::catalog_execution_parts_with_controls(ports, controls)
            .map(|(app, execution, _)| (app, execution))
    }

    fn catalog_execution_parts<F, B>(
        ports: CatalogServerPorts<F, B>,
    ) -> Result<CatalogExecutionParts, ExecutionRejection>
    where
        F: GuardedFetch + Clone + Send + Sync + 'static,
        B: BrowserBridge + Clone + Send + Sync + 'static,
    {
        Self::catalog_execution_parts_with_controls(ports, ProviderControls::default())
    }

    fn catalog_execution_parts_with_controls<F, B>(
        ports: CatalogServerPorts<F, B>,
        controls: ProviderControls,
    ) -> Result<CatalogExecutionParts, ExecutionRejection>
    where
        F: GuardedFetch + Clone + Send + Sync + 'static,
        B: BrowserBridge + Clone + Send + Sync + 'static,
    {
        let native = ServerNativeHost::from_qualified_host_config(
            ports.native.nodes,
            ports.native.inventory,
            ports.native.default_container,
        );
        #[cfg(target_os = "linux")]
        let native = native.with_qualified_linux_brokers(ports.native.linux_brokers)?;
        let native = Arc::new(native);
        Self::inline_builtin_execution(
            InlineServerPorts {
                profile: ports.profile,
                providers: ports.providers,
                factory: ports.factory,
                native,
                builtins: ports.builtins,
                restricted_machine: ports.restricted_machine,
                admission: ports.admission,
                principals: ports.principals,
                identity: ports.identity,
            },
            controls,
        )
    }
}

#[cfg(test)]
#[path = "builtin_execution/command_tests.rs"]
mod command_tests;
