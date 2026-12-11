//! Executable GraphQL schema with mandatory request admission.

mod execution;
mod profile_schema;

pub use profile_schema::GraphqlProviderBundle;
use profile_schema::{CompatibilityProviders, ProfileSchema};
use std::sync::Arc;

use async_graphql::{Context, EmptySubscription, ErrorExtensions, MergedObject, Object, Schema};

use crate::{
    Domain, HostSurfaceProfile, RootKind, Scope, ScopePolicy,
    authorization::introspection,
    configuration::ConfigurationProvider,
    console::ConsoleProvider,
    definition::DefinitionProvider,
    execution::{
        ContinueSessionInput, ControlPlaneResult, ExecutionPrincipal, ExecutionProvider,
        ExecutionRejection, RerunSessionInput, ResumeSessionInput, ResumeSessionOptionsInput,
        SessionMutationPayload, StopSessionInput,
    },
    handover::TaskHandoverProvider,
    plugin::{PluginMutation, PluginProvider, PluginQuery},
    registry::{
        ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterMutableWorkflowInput,
        RegistryPrincipal, SetWorkflowActivationInput, UpdateMutableWorkflowInput,
        WorkflowActivationState, WorkflowFilter, WorkflowListPayload, WorkflowMutationPayload,
        WorkflowQueryPayload, WorkflowRegistryProvider, WorkflowTargetInput,
    },
    routine::{RoutineMutation, RoutineProvider, RoutineQuery},
};

/// An executable, profile-bound schema with an injected workflow registry.
pub struct GraphqlSchema {
    profile: HostSurfaceProfile,
    schema: MountedSchema,
    restricted_machine: bool,
    operator_host: Option<Arc<dyn crate::operator::InstanceControlHost>>,
    view_sources: Option<ViewSources>,
}

/// Host-owned sources used by loop, session and instance views.
pub struct ViewSources {
    pub loop_views: Arc<dyn crate::loop_views::LoopViewSource>,
    pub session_list: Arc<dyn crate::session_views::SessionListSource>,
    pub session_views: Arc<dyn crate::session_views::SessionViewSource>,
    pub instance_views: Arc<dyn crate::instance_views::InstanceViewSource>,
}

enum MountedSchema {
    PluginOnly(Schema<PluginQuery, PluginMutation, EmptySubscription>),
    Registry(Schema<RegistryQuery, RegistryMutation, EmptySubscription>),
    Plugins(Schema<CombinedQuery, CombinedMutation, EmptySubscription>),
    Routines(Schema<HostQuery, HostMutation, EmptySubscription>),
    Profiled(ProfileSchema),
}

#[derive(MergedObject)]
#[graphql(name = "Query")]
struct RegistryQuery(QueryRoot);
#[derive(MergedObject)]
#[graphql(name = "Mutation")]
struct RegistryMutation(MutationRoot);

#[derive(MergedObject)]
#[graphql(name = "Query")]
struct CombinedQuery(QueryRoot, PluginQuery);
#[derive(MergedObject)]
#[graphql(name = "Mutation")]
struct CombinedMutation(MutationRoot, PluginMutation);

#[derive(MergedObject)]
#[graphql(name = "Query")]
struct HostQuery(QueryRoot, PluginQuery, RoutineQuery);
#[derive(MergedObject)]
#[graphql(name = "Mutation")]
struct HostMutation(MutationRoot, PluginMutation, RoutineMutation);

impl GraphqlSchema {
    /// Mount only the invocation-scoped plugin GraphQL operations.
    #[must_use]
    pub fn plugin_only(plugins: Arc<dyn PluginProvider>) -> Self {
        Self {
            profile: HostSurfaceProfile::ServeMachine,
            restricted_machine: false,
            operator_host: None,
            view_sources: None,
            schema: MountedSchema::PluginOnly(
                Schema::build(
                    PluginQuery(Arc::clone(&plugins)),
                    PluginMutation(plugins),
                    EmptySubscription,
                )
                .finish(),
            ),
        }
    }
    /// Mount the currently implemented workflow registry domain.
    #[must_use]
    pub fn new(profile: HostSurfaceProfile, registry: Arc<dyn WorkflowRegistryProvider>) -> Self {
        Self {
            profile,
            restricted_machine: false,
            operator_host: None,
            view_sources: None,
            schema: MountedSchema::Registry(
                Schema::build(
                    RegistryQuery(QueryRoot(Arc::clone(&registry))),
                    RegistryMutation(MutationRoot(registry)),
                    EmptySubscription,
                )
                .finish(),
            ),
        }
    }

    /// Mount both the workflow registry and the actual host plugin provider.
    #[must_use]
    pub fn with_plugins(
        profile: HostSurfaceProfile,
        registry: Arc<dyn WorkflowRegistryProvider>,
        plugins: Arc<dyn PluginProvider>,
    ) -> Self {
        Self {
            profile,
            restricted_machine: false,
            operator_host: None,
            view_sources: None,
            schema: MountedSchema::Plugins(
                Schema::build(
                    CombinedQuery(
                        QueryRoot(Arc::clone(&registry)),
                        PluginQuery(Arc::clone(&plugins)),
                    ),
                    CombinedMutation(MutationRoot(registry), PluginMutation(plugins)),
                    EmptySubscription,
                )
                .finish(),
            ),
        }
    }

    /// Build a host schema with the durable routine provider where the profile permits it.
    #[must_use]
    pub fn with_routines(
        profile: HostSurfaceProfile,
        registry: Arc<dyn WorkflowRegistryProvider>,
        plugins: Arc<dyn PluginProvider>,
        routines: Arc<RoutineProvider>,
        restricted_machine: bool,
    ) -> Self {
        if !profile.mounts(Domain::Routine) {
            return Self::with_plugins(profile, registry, plugins);
        }
        Self {
            profile,
            restricted_machine,
            operator_host: None,
            view_sources: None,
            schema: MountedSchema::Routines(
                Schema::build(
                    HostQuery(
                        QueryRoot(Arc::clone(&registry)),
                        PluginQuery(Arc::clone(&plugins)),
                        RoutineQuery(Arc::clone(&routines)),
                    ),
                    HostMutation(
                        MutationRoot(registry),
                        PluginMutation(plugins),
                        RoutineMutation(routines),
                    ),
                    EmptySubscription,
                )
                .finish(),
            ),
        }
    }

    /// Mount the supplied executable domain providers for the selected host profile.
    #[must_use]
    #[allow(clippy::too_many_arguments)]
    pub fn with_domains(
        profile: HostSurfaceProfile,
        registry: Arc<dyn WorkflowRegistryProvider>,
        plugins: Arc<dyn PluginProvider>,
        routines: Arc<RoutineProvider>,
        definition: Arc<DefinitionProvider>,
        handover: Arc<dyn TaskHandoverProvider>,
        execution: Arc<dyn ExecutionProvider>,
        console: Arc<dyn ConsoleProvider>,
        configuration: Arc<dyn ConfigurationProvider>,
        restricted_machine: bool,
    ) -> Self {
        Self {
            profile,
            schema: MountedSchema::Profiled(ProfileSchema::compatibility(
                profile,
                CompatibilityProviders {
                    registry,
                    plugins,
                    routines,
                    definition,
                    handover,
                    execution,
                    console,
                    configuration,
                },
            )),
            restricted_machine: restricted_machine && profile == HostSurfaceProfile::ServeMachine,
            operator_host: None,
            view_sources: None,
        }
    }

    /// Mount every provider declared for the selected GraphQL host profile.
    #[must_use]
    pub fn with_full_providers(
        profile: HostSurfaceProfile,
        providers: GraphqlProviderBundle,
        restricted_machine: bool,
    ) -> Self {
        Self {
            profile,
            schema: MountedSchema::Profiled(ProfileSchema::full(profile, providers)),
            restricted_machine: restricted_machine && profile == HostSurfaceProfile::ServeMachine,
            operator_host: None,
            view_sources: None,
        }
    }

    /// Attach the host-owned operator control implementation.
    #[must_use]
    pub fn with_instance_control(
        mut self,
        host: Arc<dyn crate::operator::InstanceControlHost>,
    ) -> Self {
        self.operator_host = Some(host);
        self
    }

    /// Attach the host-owned view sources.
    #[must_use]
    pub fn with_view_sources(mut self, sources: ViewSources) -> Self {
        self.view_sources = Some(sources);
        self
    }

    /// SDL of the executable schema available through this boundary.
    #[must_use]
    pub fn sdl(&self) -> String {
        match &self.schema {
            MountedSchema::PluginOnly(schema) => schema.sdl(),
            MountedSchema::Registry(schema) => schema.sdl(),
            MountedSchema::Plugins(schema) => schema.sdl(),
            MountedSchema::Routines(schema) => schema.sdl(),
            MountedSchema::Profiled(schema) => schema.sdl(),
        }
    }
}

struct MountedPolicy {
    profile: HostSurfaceProfile,
    plugins: bool,
    routines: bool,
    profile_domains: bool,
    new_domain_identity: bool,
}

impl ScopePolicy for MountedPolicy {
    fn required_scope(&self, root: RootKind, field: &str) -> Option<Scope> {
        if introspection(field) {
            return self.profile.required_scope(root, field);
        }
        self.profile
            .root(root, field)
            .filter(|field| match field.domain {
                Domain::Plugins => self.plugins,
                Domain::WorkflowRegistry => true,
                Domain::Routine => self.routines,
                Domain::Ask | Domain::BotsCatalogPairingRemotes => self.new_domain_identity,
                Domain::WorkflowDefinition
                | Domain::TaskHandover
                | Domain::WorkflowExecution
                | Domain::SessionControl
                | Domain::Console
                | Domain::Configuration => self.profile_domains,
            })
            .map(|field| field.scope)
    }
}

struct QueryRoot(Arc<dyn WorkflowRegistryProvider>);

#[Object(name = "WorkflowRegistryQuery")]
impl QueryRoot {
    async fn workflows(
        &self,
        ctx: &Context<'_>,
        filter: Option<WorkflowFilter>,
    ) -> async_graphql::Result<WorkflowListPayload> {
        let principal = ctx.data::<RegistryPrincipal>()?;
        Ok(
            match self
                .0
                .workflows(principal, filter.unwrap_or_default())
                .await
            {
                Ok(workflows) => WorkflowListPayload {
                    workflows,
                    errors: Vec::new(),
                },
                Err(error) => WorkflowListPayload {
                    workflows: Vec::new(),
                    errors: vec![error.into()],
                },
            },
        )
    }

    async fn workflow(
        &self,
        ctx: &Context<'_>,
        target: WorkflowTargetInput,
    ) -> async_graphql::Result<WorkflowQueryPayload> {
        let principal = ctx.data::<RegistryPrincipal>()?;
        Ok(match self.0.workflow(principal, target).await {
            Ok(workflow) => WorkflowQueryPayload {
                workflow: Some(workflow),
                errors: Vec::new(),
            },
            Err(error) => WorkflowQueryPayload {
                workflow: None,
                errors: vec![error.into()],
            },
        })
    }
}

struct MutationRoot(Arc<dyn WorkflowRegistryProvider>);

#[Object(name = "WorkflowRegistryMutation")]
impl MutationRoot {
    async fn register_mutable_workflow(
        &self,
        ctx: &Context<'_>,
        input: RegisterMutableWorkflowInput,
    ) -> async_graphql::Result<WorkflowMutationPayload> {
        let principal = ctx.data::<RegistryPrincipal>()?;
        let result = match input.admit(principal) {
            Ok(request) => self.0.register_mutable_workflow(principal, request).await,
            Err(error) => Err(error),
        };
        Ok(result.unwrap_or_else(WorkflowMutationPayload::rejected))
    }

    async fn update_mutable_workflow(
        &self,
        ctx: &Context<'_>,
        input: UpdateMutableWorkflowInput,
    ) -> async_graphql::Result<WorkflowMutationPayload> {
        let principal = ctx.data::<RegistryPrincipal>()?;
        let result = match input.admit(principal) {
            Ok(request) => self.0.update_mutable_workflow(principal, request).await,
            Err(error) => Err(error),
        };
        Ok(result.unwrap_or_else(WorkflowMutationPayload::rejected))
    }

    async fn delete_mutable_workflow(
        &self,
        ctx: &Context<'_>,
        input: DeleteMutableWorkflowInput,
    ) -> async_graphql::Result<WorkflowMutationPayload> {
        let principal = ctx.data::<RegistryPrincipal>()?;
        Ok(self
            .0
            .delete_mutable_workflow(principal, input)
            .await
            .unwrap_or_else(WorkflowMutationPayload::rejected))
    }

    async fn activate_workflow(
        &self,
        ctx: &Context<'_>,
        input: SetWorkflowActivationInput,
    ) -> async_graphql::Result<WorkflowMutationPayload> {
        self.set_activation(ctx, input, WorkflowActivationState::Active)
            .await
    }

    async fn deactivate_workflow(
        &self,
        ctx: &Context<'_>,
        input: SetWorkflowActivationInput,
    ) -> async_graphql::Result<WorkflowMutationPayload> {
        self.set_activation(ctx, input, WorkflowActivationState::Deactivated)
            .await
    }

    async fn consolidate_workflows(
        &self,
        ctx: &Context<'_>,
        input: ConsolidateWorkflowsInput,
    ) -> async_graphql::Result<WorkflowMutationPayload> {
        let principal = ctx.data::<RegistryPrincipal>()?;
        let result = match input.replacement.validate(principal) {
            Ok(()) => self.0.consolidate_workflows(principal, input).await,
            Err(error) => Err(error),
        };
        Ok(result.unwrap_or_else(WorkflowMutationPayload::rejected))
    }
}

impl MutationRoot {
    async fn set_activation(
        &self,
        ctx: &Context<'_>,
        input: SetWorkflowActivationInput,
        state: WorkflowActivationState,
    ) -> async_graphql::Result<WorkflowMutationPayload> {
        let principal = ctx.data::<RegistryPrincipal>()?;
        Ok(self
            .0
            .set_workflow_activation(principal, input, state)
            .await
            .unwrap_or_else(WorkflowMutationPayload::rejected))
    }
}

// The CLI profile mounts session control but does not publish workflow execution.
struct SessionMutation(Arc<dyn ExecutionProvider>);
fn session_principal<'a>(ctx: &'a Context<'_>) -> async_graphql::Result<&'a ExecutionPrincipal> {
    let principal = ctx.data::<ExecutionPrincipal>()?;
    if !principal.scope().allows(Scope::Operate) || !principal.locally_trusted() {
        return Err(async_graphql::Error::new("scope_insufficient")
            .extend_with(|_, ext| ext.set("code", "scope_insufficient")));
    }
    Ok(principal)
}
fn execution_error(error: ExecutionRejection) -> async_graphql::Error {
    async_graphql::Error::new(error.message).extend_with(|_, ext| ext.set("code", error.code))
}
#[Object]
impl SessionMutation {
    async fn rerun_session(
        &self,
        ctx: &Context<'_>,
        input: RerunSessionInput,
    ) -> async_graphql::Result<SessionMutationPayload> {
        self.0
            .rerun_session(session_principal(ctx)?, input)
            .await
            .map_err(execution_error)
    }
    async fn resume_session(
        &self,
        ctx: &Context<'_>,
        input: ResumeSessionInput,
        options: Option<ResumeSessionOptionsInput>,
    ) -> async_graphql::Result<SessionMutationPayload> {
        self.0
            .resume_session_with_options(
                session_principal(ctx)?,
                input,
                options.unwrap_or_default(),
            )
            .await
            .map_err(execution_error)
    }
    async fn stop_session(
        &self,
        ctx: &Context<'_>,
        input: StopSessionInput,
    ) -> async_graphql::Result<SessionMutationPayload> {
        self.0
            .stop_session(session_principal(ctx)?, input)
            .await
            .map_err(execution_error)
    }
    async fn continue_session(
        &self,
        ctx: &Context<'_>,
        input: ContinueSessionInput,
    ) -> async_graphql::Result<ControlPlaneResult> {
        self.0
            .continue_session(session_principal(ctx)?, input)
            .await
            .map_err(execution_error)
    }
}
