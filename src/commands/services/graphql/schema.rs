//! The local-owner CLI is a trusted operator and uses Admin scope.
use crate::{
    cli::exit::ExitStatus,
    composition::{
        Composition,
        graphql_bundle::{self, HostAuthorityConfig},
        session_store::LocalSessionStore,
    },
};
use noko_graphql::{
    Scope, plugin::PluginPrincipal, registry::RegistryPrincipal, routine::RoutinePrincipal,
    session_views::SessionViewProvider,
};
use std::{collections::BTreeMap, sync::Arc};

pub(super) async fn run(
    ctx: &Composition,
    action: &str,
    query: Option<String>,
    operation: Option<String>,
    variables: serde_json::Value,
) -> Result<ExitStatus, String> {
    let store = LocalSessionStore::open(ctx).map_err(|e| e.to_string())?;
    let event_root = ctx
        .runtime_config()
        .map_err(|e| e.to_string())?
        .paths
        .event_root
        .clone();
    let schema = build_schema(
        ctx,
        &store,
        action != "schema",
        event_root,
        "default".into(),
    )
    .await?;
    if action == "schema" {
        println!("{}", schema.sdl());
        return Ok(ExitStatus::Success);
    }
    let query = query.ok_or("missing query")?;
    let provider = SessionViewProvider(Arc::new(super::session::LocalViews(store.store.clone())));
    let response = execute_request(&schema, query, operation, variables, Some(provider)).await;
    let status = if response.errors.is_empty() {
        ExitStatus::Success
    } else {
        ExitStatus::Failure
    };
    println!(
        "{}",
        serde_json::to_string(&response).map_err(|e| e.to_string())?
    );
    Ok(status)
}

pub(in crate::commands::services) async fn build_schema(
    ctx: &Composition,
    store: &LocalSessionStore,
    execution_enabled: bool,
    event_root: std::path::PathBuf,
    routine_root: String,
) -> Result<noko_graphql::GraphqlSchema, String> {
    noko_fsafe::ensure_private_dir(&ctx.app_root, &Default::default())
        .map_err(|e| e.to_string())?;
    let mutable = noko_registry::mutable::MutableRegistry::new(
        ctx.app_root.join("tmp/graphql-registry"),
        ctx.app_root.join("tmp"),
    );
    let defaults = noko_server::configuration::provider::ConfigurationDefaults {
        profile: "default".into(),
        assistance: "on".into(),
        vendor: "openai".into(),
        model: "default".into(),
        model_catalogs: vec![noko_graphql::configuration::ModelCatalog {
            vendor: "openai".into(),
            models: vec!["default".into()],
        }],
        color_scheme: "light".into(),
        color_options: vec!["light".into()],
        http_enabled: false,
        http_port: 8787,
        bound_port: None,
    };
    let invocations = noko_plugin::invocation::PluginInvocationRegistry::new();
    let execution: Arc<dyn noko_graphql::execution::ExecutionProvider> = if execution_enabled {
        crate::composition::execution_factory::build(ctx, &event_root, store, &invocations)
            .await?
            .provider
    } else {
        Arc::new(noko_graphql::execution::SqliteExecutionProvider::new(
            store.store.clone(),
            Arc::new(ReadOnlyFactory),
            Arc::new(noko_clock::SystemClock),
        ))
    };
    let roots = graphql_bundle::host_roots(
        ctx,
        HostAuthorityConfig {
            registry: noko_registry::service::RegistryService::new(mutable),
            definitions_root: Arc::new(
                noko_fsafe::Root::open(&ctx.app_root, true, None).map_err(|e| e.to_string())?,
            ),
            definitions: BTreeMap::new(),
            definition_policy: Arc::new(graphql_bundle::DefinitionPolicy),
            handover_policies: vec![],
            execution,
            invocations,
            event_root,
            routine_root,
            configuration: defaults,
            api_url: None,
        },
    )?;
    let schema = graphql_bundle::cli_schema(ctx, store, roots)?;
    Ok(schema)
}

pub(super) async fn execute(
    ctx: &Composition,
    store: &LocalSessionStore,
    query: &str,
    variables: serde_json::Value,
    provider: Option<SessionViewProvider>,
) -> Result<async_graphql::Response, String> {
    let event_root = ctx
        .runtime_config()
        .map_err(|e| e.to_string())?
        .paths
        .event_root
        .clone();
    let schema = build_schema(ctx, store, false, event_root, "default".into()).await?;
    Ok(execute_request(&schema, query.to_owned(), None, variables, provider).await)
}

pub(in crate::commands::services) async fn execute_request(
    schema: &noko_graphql::GraphqlSchema,
    query: String,
    operation: Option<String>,
    variables: serde_json::Value,
    provider: Option<SessionViewProvider>,
) -> async_graphql::Response {
    let len = query.len() + variables.to_string().len();
    let mut request = async_graphql::Request::new(query)
        .variables(async_graphql::Variables::from_json(variables));
    if let Some(operation) = operation {
        request = request.operation_name(operation);
    }
    if let Some(provider) = provider {
        request = request.data(provider);
    }
    let scope = Scope::Admin;
    let principal = RegistryPrincipal {
        id: crate::composition::session_store::local_session_owner_id(),
        locally_trusted: true,
        authoring: true,
    };
    schema
        .execute_authenticated(
            len,
            request,
            scope,
            principal,
            PluginPrincipal::Host,
            RoutinePrincipal {
                scope,
                machine: false,
                authenticated: true,
            },
            true,
        )
        .await
        .unwrap_or_else(|error| {
            async_graphql::Response::from_errors(vec![async_graphql::ServerError::new(
                error.to_string(),
                None,
            )])
        })
}

// Schema inspection and session views never dispatch workflows, so they do not
// need to provision execution routes or native hosts.
struct ReadOnlyFactory;
impl noko_graphql::execution::ExecutionFactory for ReadOnlyFactory {
    fn resolve(
        &self,
        _: &str,
        _: Option<&str>,
    ) -> Result<noko_graphql::execution::TrustedWorkflow, noko_graphql::execution::ExecutionRejection>
    {
        Err(read_only_rejection())
    }

    fn driver(
        &self,
        _: &noko_workflow::validate::ValidatedWorkflow,
        _: &noko_workflow::validate::NodePayloads,
    ) -> Result<
        noko_runner::dispatch::driver::DispatchDriver,
        noko_graphql::execution::ExecutionRejection,
    > {
        Err(read_only_rejection())
    }
}

fn read_only_rejection() -> noko_graphql::execution::ExecutionRejection {
    noko_graphql::execution::ExecutionRejection {
        code: "EXECUTION_UNAVAILABLE".into(),
        message: "Execution is unavailable for this command".into(),
    }
}
