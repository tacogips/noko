//! Profile-specific composition of the executable domain providers.

use std::sync::Arc;

use async_graphql::{
    EmptySubscription, MergedObject, ObjectType, Request, Response, Schema,
    async_trait::async_trait,
};

use super::{MutationRoot, QueryRoot, SessionMutation};
use crate::{
    HostSurfaceProfile,
    configuration::{ConfigurationMutation, ConfigurationProvider, ConfigurationQuery},
    console::{ConsoleProvider, ConsoleQuery},
    definition::{DefinitionMutation, DefinitionProvider, DefinitionQuery},
    execution::{ExecutionMutation, ExecutionProvider, ExecutionQuery},
    handover::{HandoverMutation, HandoverQuery, TaskHandoverProvider},
    instance_views::{InstanceViewMutation, InstanceViewQuery},
    loop_views::LoopViewQuery,
    manager::{ManagerMutation, ManagerQuery},
    operator::{OperatorMutation, OperatorQuery},
    plugin::{PluginMutation, PluginProvider, PluginQuery},
    providers::{ProvidersMutation, ProvidersProvider, ProvidersQuery},
    registry::WorkflowRegistryProvider,
    routine::{RoutineMutation, RoutineProvider, RoutineQuery},
    session_views::{CliExecutionMutation, SessionViewQuery},
};

/// Host-provided executable services for the complete GraphQL profile inventory.
pub struct GraphqlProviderBundle {
    pub registry: Arc<dyn WorkflowRegistryProvider>,
    pub plugins: Arc<dyn PluginProvider>,
    pub routines: Arc<RoutineProvider>,
    pub definition: Arc<DefinitionProvider>,
    pub handover: Arc<dyn TaskHandoverProvider>,
    pub execution: Arc<dyn ExecutionProvider>,
    pub console: Arc<dyn ConsoleProvider>,
    pub configuration: Arc<dyn ConfigurationProvider>,
    pub providers: Arc<dyn ProvidersProvider>,
}

pub(super) struct CompatibilityProviders {
    pub(super) registry: Arc<dyn WorkflowRegistryProvider>,
    pub(super) plugins: Arc<dyn PluginProvider>,
    pub(super) routines: Arc<RoutineProvider>,
    pub(super) definition: Arc<DefinitionProvider>,
    pub(super) handover: Arc<dyn TaskHandoverProvider>,
    pub(super) execution: Arc<dyn ExecutionProvider>,
    pub(super) console: Arc<dyn ConsoleProvider>,
    pub(super) configuration: Arc<dyn ConfigurationProvider>,
}

struct AdditionalProviders {
    providers: Arc<dyn ProvidersProvider>,
}

#[derive(MergedObject)]
struct MachineQuery(
    SessionViewQuery,
    LoopViewQuery,
    InstanceViewQuery,
    ManagerQuery,
    QueryRoot,
    PluginQuery,
    RoutineQuery,
    DefinitionQuery,
    HandoverQuery,
    ExecutionQuery,
);
#[derive(MergedObject)]
struct MachineMutation(
    InstanceViewMutation,
    ManagerMutation,
    MutationRoot,
    PluginMutation,
    RoutineMutation,
    DefinitionMutation,
    HandoverMutation,
    ExecutionMutation,
);

#[derive(MergedObject)]
struct BrowserQuery(
    SessionViewQuery,
    LoopViewQuery,
    InstanceViewQuery,
    OperatorQuery,
    ManagerQuery,
    QueryRoot,
    PluginQuery,
    DefinitionQuery,
    HandoverQuery,
    ExecutionQuery,
    ConsoleQuery,
    ConfigurationQuery,
);
#[derive(MergedObject)]
struct BrowserMutation(
    InstanceViewMutation,
    OperatorMutation,
    ManagerMutation,
    MutationRoot,
    PluginMutation,
    DefinitionMutation,
    HandoverMutation,
    ExecutionMutation,
    ConfigurationMutation,
);

#[derive(MergedObject)]
struct CliQuery(
    LoopViewQuery,
    InstanceViewQuery,
    ManagerQuery,
    SessionViewQuery,
    ExecutionQuery,
    QueryRoot,
    PluginQuery,
    RoutineQuery,
    DefinitionQuery,
    HandoverQuery,
);
#[derive(MergedObject)]
struct CliMutation(
    InstanceViewMutation,
    ManagerMutation,
    MutationRoot,
    PluginMutation,
    RoutineMutation,
    DefinitionMutation,
    HandoverMutation,
    SessionMutation,
    CliExecutionMutation,
);

#[derive(MergedObject)]
struct AppQuery(
    SessionViewQuery,
    LoopViewQuery,
    InstanceViewQuery,
    ManagerQuery,
    QueryRoot,
    PluginQuery,
    RoutineQuery,
    DefinitionQuery,
    ExecutionQuery,
    ConsoleQuery,
    ConfigurationQuery,
);
#[derive(MergedObject)]
struct AppMutation(
    InstanceViewMutation,
    ManagerMutation,
    MutationRoot,
    PluginMutation,
    RoutineMutation,
    DefinitionMutation,
    ExecutionMutation,
    ConfigurationMutation,
);

#[derive(MergedObject)]
#[graphql(name = "Query")]
struct CompatibilityQuery<Q: ObjectType>(Q);
#[derive(MergedObject)]
#[graphql(name = "Mutation")]
struct CompatibilityMutation<M: ObjectType>(M);

#[derive(MergedObject)]
#[graphql(name = "Query")]
struct FullQuery<Q: ObjectType>(Q, ProvidersQuery);
#[derive(MergedObject)]
#[graphql(name = "Mutation")]
struct FullMutation<M: ObjectType>(M, ProvidersMutation);

#[async_trait]
trait ExecutableProfile: Send + Sync {
    fn sdl(&self) -> String;
    async fn execute(&self, request: Request) -> Response;
}

#[async_trait]
impl<Q: ObjectType + 'static, M: ObjectType + 'static> ExecutableProfile
    for Schema<Q, M, EmptySubscription>
{
    fn sdl(&self) -> String {
        self.sdl()
    }

    async fn execute(&self, request: Request) -> Response {
        self.execute(request).await
    }
}

pub(super) struct ProfileSchema {
    engine: Box<dyn ExecutableProfile>,
    pub(super) full: bool,
}

impl ProfileSchema {
    pub(super) fn compatibility(profile: HostSurfaceProfile, base: CompatibilityProviders) -> Self {
        Self::new(profile, base, None)
    }

    pub(super) fn full(profile: HostSurfaceProfile, bundle: GraphqlProviderBundle) -> Self {
        let GraphqlProviderBundle {
            registry,
            plugins,
            routines,
            definition,
            handover,
            execution,
            console,
            configuration,
            providers,
        } = bundle;
        Self::new(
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
            Some(AdditionalProviders { providers }),
        )
    }

    fn new(
        profile: HostSurfaceProfile,
        base: CompatibilityProviders,
        extra: Option<AdditionalProviders>,
    ) -> Self {
        let CompatibilityProviders {
            registry,
            plugins,
            routines,
            definition,
            handover,
            execution,
            console,
            configuration,
        } = base;
        let full = extra.is_some();
        let engine = match profile {
            HostSurfaceProfile::ServeMachine => build_profile(
                MachineQuery(
                    SessionViewQuery,
                    LoopViewQuery,
                    InstanceViewQuery,
                    ManagerQuery(Arc::clone(&execution)),
                    QueryRoot(Arc::clone(&registry)),
                    PluginQuery(Arc::clone(&plugins)),
                    RoutineQuery(Arc::clone(&routines)),
                    DefinitionQuery(Arc::clone(&definition)),
                    HandoverQuery(Arc::clone(&handover)),
                    ExecutionQuery(Arc::clone(&execution)),
                ),
                MachineMutation(
                    InstanceViewMutation,
                    ManagerMutation(Arc::clone(&execution)),
                    MutationRoot(Arc::clone(&registry)),
                    PluginMutation(Arc::clone(&plugins)),
                    RoutineMutation(Arc::clone(&routines)),
                    DefinitionMutation(Arc::clone(&definition)),
                    HandoverMutation(Arc::clone(&handover)),
                    ExecutionMutation(Arc::clone(&execution)),
                ),
                extra,
            ),
            HostSurfaceProfile::ServeBrowser => build_profile(
                BrowserQuery(
                    SessionViewQuery,
                    LoopViewQuery,
                    InstanceViewQuery,
                    OperatorQuery,
                    ManagerQuery(Arc::clone(&execution)),
                    QueryRoot(Arc::clone(&registry)),
                    PluginQuery(Arc::clone(&plugins)),
                    DefinitionQuery(Arc::clone(&definition)),
                    HandoverQuery(Arc::clone(&handover)),
                    ExecutionQuery(Arc::clone(&execution)),
                    ConsoleQuery(Arc::clone(&console)),
                    ConfigurationQuery(Arc::clone(&configuration)),
                ),
                BrowserMutation(
                    InstanceViewMutation,
                    OperatorMutation,
                    ManagerMutation(Arc::clone(&execution)),
                    MutationRoot(Arc::clone(&registry)),
                    PluginMutation(Arc::clone(&plugins)),
                    DefinitionMutation(Arc::clone(&definition)),
                    HandoverMutation(Arc::clone(&handover)),
                    ExecutionMutation(Arc::clone(&execution)),
                    ConfigurationMutation(Arc::clone(&configuration)),
                ),
                extra,
            ),
            HostSurfaceProfile::CliLibrary => build_profile(
                CliQuery(
                    LoopViewQuery,
                    InstanceViewQuery,
                    ManagerQuery(Arc::clone(&execution)),
                    SessionViewQuery,
                    ExecutionQuery(Arc::clone(&execution)),
                    QueryRoot(Arc::clone(&registry)),
                    PluginQuery(Arc::clone(&plugins)),
                    RoutineQuery(Arc::clone(&routines)),
                    DefinitionQuery(Arc::clone(&definition)),
                    HandoverQuery(Arc::clone(&handover)),
                ),
                CliMutation(
                    InstanceViewMutation,
                    ManagerMutation(Arc::clone(&execution)),
                    MutationRoot(Arc::clone(&registry)),
                    PluginMutation(Arc::clone(&plugins)),
                    RoutineMutation(Arc::clone(&routines)),
                    DefinitionMutation(Arc::clone(&definition)),
                    HandoverMutation(Arc::clone(&handover)),
                    SessionMutation(Arc::clone(&execution)),
                    CliExecutionMutation(Arc::clone(&execution)),
                ),
                extra,
            ),
            HostSurfaceProfile::NokoApp => build_profile(
                AppQuery(
                    SessionViewQuery,
                    LoopViewQuery,
                    InstanceViewQuery,
                    ManagerQuery(Arc::clone(&execution)),
                    QueryRoot(Arc::clone(&registry)),
                    PluginQuery(Arc::clone(&plugins)),
                    RoutineQuery(Arc::clone(&routines)),
                    DefinitionQuery(Arc::clone(&definition)),
                    ExecutionQuery(Arc::clone(&execution)),
                    ConsoleQuery(Arc::clone(&console)),
                    ConfigurationQuery(Arc::clone(&configuration)),
                ),
                AppMutation(
                    InstanceViewMutation,
                    ManagerMutation(Arc::clone(&execution)),
                    MutationRoot(Arc::clone(&registry)),
                    PluginMutation(Arc::clone(&plugins)),
                    RoutineMutation(Arc::clone(&routines)),
                    DefinitionMutation(Arc::clone(&definition)),
                    ExecutionMutation(Arc::clone(&execution)),
                    ConfigurationMutation(Arc::clone(&configuration)),
                ),
                extra,
            ),
        };
        Self { engine, full }
    }

    pub(super) fn sdl(&self) -> String {
        self.engine.sdl()
    }

    pub(super) async fn execute(&self, request: Request) -> Response {
        self.engine.execute(request).await
    }
}

fn build_profile<Q: ObjectType + 'static, M: ObjectType + 'static>(
    query: Q,
    mutation: M,
    additional: Option<AdditionalProviders>,
) -> Box<dyn ExecutableProfile> {
    match additional {
        Some(AdditionalProviders { providers }) => Box::new(
            Schema::build(
                FullQuery(query, ProvidersQuery(Arc::clone(&providers))),
                FullMutation(mutation, ProvidersMutation(providers)),
                EmptySubscription,
            )
            .finish(),
        ),
        None => Box::new(
            Schema::build(
                CompatibilityQuery(query),
                CompatibilityMutation(mutation),
                EmptySubscription,
            )
            .finish(),
        ),
    }
}
