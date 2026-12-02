//! Production authorities for the long-lived listener.
use super::ServeOptions;
use crate::composition::{
    Composition,
    graphql_bundle::{self, HostAuthorityConfig},
    session_store::LocalSessionStore,
};
use noko_graphql::HostSurfaceProfile;
use noko_plugin::invocation::PluginInvocationRegistry;
use noko_server::{
    HostPrincipalSources, HttpApplication, ServerAdmission, ServerIdentity,
    assets::{AssetLocations, AssetRoutes},
};
use std::{collections::BTreeMap, sync::Arc};

pub(super) async fn build(
    ctx: &Composition,
    options: &ServeOptions,
    registry: &PluginInvocationRegistry,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<Arc<HttpApplication>, String> {
    let working_dir = options
        .working_dir
        .as_ref()
        .map_or_else(
            || ctx.cwd.clone(),
            |p| {
                if p.is_absolute() {
                    p.clone()
                } else {
                    ctx.cwd.join(p)
                }
            },
        )
        .canonicalize()
        .map_err(|e| e.to_string())?;
    let store = LocalSessionStore::open(options.session_store.as_deref(), ctx)
        .map_err(|e| e.to_string())?;
    let assembly = crate::composition::execution_factory::build_with_cancel(
        ctx,
        &working_dir,
        &store,
        registry,
        cancel,
    )
    .await?;
    let mutable = noko_registry::mutable::MutableRegistry::new(
        ctx.app_root.join("workflows/temporary-workflows"),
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
        http_enabled: true,
        http_port: options.port.max(1),
        bound_port: None,
    };
    let authority = match options.host.parse::<std::net::Ipv6Addr>() {
        Ok(host) => format!("[{host}]:{}", options.port),
        Err(_) => format!("{}:{}", options.host, options.port),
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
            execution: assembly.provider.clone(),
            invocations: registry.clone(),
            event_root: working_dir.clone(),
            routine_root: "default".into(),
            configuration: defaults,
            api_url: Some(
                format!("http://{authority}")
                    .parse()
                    .map_err(|e: url::ParseError| e.to_string())?,
            ),
        },
    )?;
    let providers = graphql_bundle::bundle(ctx, &store, roots)?;
    let keys =
        Arc::new(noko_server::api_keys::ApiKeyStore::new(&ctx.home).map_err(|e| e.to_string())?);
    let principals = Arc::new(HostPrincipalSources::new(
        registry.clone(),
        keys,
        assembly.clock.clone(),
        std::time::Instant::now,
    ));
    let schema = noko_graphql::GraphqlSchema::with_full_providers(
        HostSurfaceProfile::ServeBrowser,
        providers,
        false,
    );
    let app = HttpApplication::new(
        ServerAdmission {
            origin: format!("http://{authority}"),
            authority,
            csrf_token: Vec::new(),
            anonymous_scope: None,
        },
        Arc::new(schema),
        principals,
        new_identity(options.server_name.as_deref().unwrap_or("noko"))?,
    );
    let locations = AssetLocations {
        explicit: options.web_root.clone(),
        executable_dir: ctx.executable.parent().map(|p| p.to_owned()),
        working_dir: Some(working_dir),
        ..Default::default()
    };
    Ok(Arc::new(app.with_additional_routes(Arc::new(
        AssetRoutes::new(&locations, None),
    ))))
}

fn new_identity(name: &str) -> Result<ServerIdentity, String> {
    use ring::rand::{SecureRandom, SystemRandom};
    let mut bytes = [0u8; 16];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| "random generation failed")?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let id = format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        bytes[0],
        bytes[1],
        bytes[2],
        bytes[3],
        bytes[4],
        bytes[5],
        bytes[6],
        bytes[7],
        bytes[8],
        bytes[9],
        bytes[10],
        bytes[11],
        bytes[12],
        bytes[13],
        bytes[14],
        bytes[15]
    );
    ServerIdentity::new(id.parse().map_err(|_| "invalid server identity")?, name)
        .map_err(|e| e.to_string())
}
