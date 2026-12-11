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
    BootstrapSource, BrowserSessionPolicy, HostPrincipalSources, HttpApplication, ServerAdmission,
    ServerIdentity,
    assets::{AssetLocations, AssetRoutes},
    overview::OverviewRoutes,
    passkey_http::PasskeyRoutes,
    passkeys::PasskeyService,
};
use std::{collections::BTreeMap, sync::Arc};

pub(super) async fn build(
    ctx: &Composition,
    options: &ServeOptions,
    registry: &PluginInvocationRegistry,
    cancel: tokio_util::sync::CancellationToken,
    monitor_resume: tokio::sync::mpsc::UnboundedSender<String>,
    handoff: Arc<super::control::HandoffService>,
    probe_token: Option<String>,
) -> Result<
    (
        Arc<HttpApplication>,
        Arc<noko_store_sqlite::SqliteStore>,
        Arc<super::lifecycle::monitor_resume::ResumeNotifier>,
    ),
    String,
> {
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
    // The owner lock protects active executions while the listener reclaims
    // state belonging to terminal or unknown sessions at startup.
    sweep_native_state(&ctx.app_root, store.store.as_ref())?;
    let assembly = crate::composition::execution_factory::build_with_cancel(
        ctx,
        &working_dir,
        &store,
        registry,
        cancel.clone(),
    )
    .await?;
    let mutable = noko_registry::mutable::MutableRegistry::new(
        ctx.app_root.join("workflows/temporary-workflows"),
        ctx.app_root.join("tmp"),
    );
    let defaults = noko_server::configuration::provider::ConfigurationDefaults {
        profile: options.profile.clone(),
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
    let notifier = Arc::new(super::lifecycle::monitor_resume::ResumeNotifier::new(
        assembly.provider.clone(),
        monitor_resume,
        ctx.redactor(),
    ));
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
            execution: notifier.clone(),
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
    // WebAuthn requires a DNS relying-party identifier. The listener admits
    // localhost as an additional authority only when bound to loopback.
    let passkey_origin = format!("http://localhost:{}", options.port);
    let passkeys = match PasskeyService::new(&ctx.home, &passkey_origin) {
        Ok(service) => Some(Arc::new(service)),
        Err(error) => {
            eprintln!("passkey authentication unavailable: {error}");
            None
        }
    };
    let mut principals = HostPrincipalSources::new(
        registry.clone(),
        keys,
        assembly.clock.clone(),
        std::time::Instant::now,
    );
    if let Some(service) = &passkeys {
        principals = principals.with_browser(
            service.clone(),
            BrowserSessionPolicy {
                scope: noko_graphql::Scope::Operate,
                authoring: false,
            },
        );
    }
    let principals = Arc::new(principals);
    let views = graphql_bundle::views::views(ctx, &store, &options.profile);
    let schema = noko_graphql::GraphqlSchema::with_full_providers(
        HostSurfaceProfile::ServeBrowser,
        providers,
        false,
    )
    .with_view_sources(noko_graphql::ViewSources {
        loop_views: views.loops,
        session_list: views.sessions,
        session_views: views.session,
        instance_views: views.instances,
    })
    .with_instance_control(Arc::new(graphql_bundle::InstanceControlAdapter {
        state: Arc::new(super::ServeState {
            monitor_store: store.store.clone(),
            monitor_notifier: None,
            app_root: ctx.app_root.clone(),
            project_root: options
                .working_dir
                .clone()
                .unwrap_or_else(|| ctx.cwd.clone()),
            execution: Arc::new(
                crate::composition::execution_factory::RequestExecutionFactory {
                    registry: registry.clone(),
                    api_url: format!("http://{authority}").parse().ok(),
                },
            ),
            cancel: cancel.clone(),
            profile_root: (options.profile != "default").then(|| {
                crate::composition::instances::profile::root(&ctx.app_root, &options.profile)
            }),
        }),
    }));
    let csrf_token = noko_server::mint_csrf_token()?;
    let asset_token = csrf_token.clone();
    let mut app = HttpApplication::new(
        ServerAdmission {
            origin: format!("http://{authority}"),
            authority,
            csrf_token,
            anonymous_scope: None,
        },
        Arc::new(schema),
        principals.clone(),
        new_identity(options.server_name.as_deref().unwrap_or("noko"))?,
    )
    .with_bootstrap_source(BootstrapSource {
        profile: options.profile.clone(),
        capabilities: vec!["workflows".into()],
        configured_port: Some(options.port),
        revision: 0,
    });
    if options
        .host
        .parse::<std::net::IpAddr>()
        .is_ok_and(|ip| ip.is_loopback())
    {
        app = app.with_localhost_alias(options.port);
    }
    if let Some(token) = probe_token {
        app = app.with_loopback_probe_token(token.into());
    }
    if let Ok(ip) = options.host.parse::<std::net::IpAddr>() {
        let alias = match ip {
            std::net::IpAddr::V4(ip) if ip.is_unspecified() => {
                Some(std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST))
            }
            std::net::IpAddr::V6(ip) if ip.is_unspecified() => {
                Some(std::net::IpAddr::V6(std::net::Ipv6Addr::LOCALHOST))
            }
            _ => None,
        };
        if let Some(ip) = alias {
            let authority = std::net::SocketAddr::new(ip, options.port).to_string();
            app = app.with_loopback_alias(authority.clone(), format!("http://{authority}"));
        }
    }
    let overview_ctx = Composition {
        parity_overrides: ctx.parity_overrides.clone(),
        env: ctx.env.clone(),
        home: ctx.home.clone(),
        cwd: working_dir.clone(),
        app_root: ctx.app_root.clone(),
        executable: ctx.executable.clone(),
    };
    let overview_profile = (options.profile != "default")
        .then(|| crate::composition::instances::profile::root(&ctx.app_root, &options.profile));
    let locations = AssetLocations {
        explicit: options.web_root.clone(),
        executable_dir: ctx.executable.parent().map(|p| p.to_owned()),
        working_dir: Some(working_dir),
        ..Default::default()
    };
    let assets = Arc::new(AssetRoutes::new(&locations, None).with_csrf_token(asset_token));
    let overview = Arc::new(OverviewRoutes::with_counts(
        Arc::new(move || {
            crate::composition::instances::profile::scope_sync(overview_profile.clone(), || {
                let instances = crate::composition::instances::store::list(
                    &overview_ctx.home,
                    &overview_ctx.cwd,
                    "all",
                )
                .map_err(|_| ())?;
                // A nonempty inventory requires generation observations from
                // serving controllers, which this host does not yet publish.
                if instances.is_empty() {
                    Ok((0, 0))
                } else {
                    Err(())
                }
            })
        }),
        Some(assets),
    ));
    let routes = Arc::new(match passkeys {
        Some(service) => PasskeyRoutes::new(service, assembly.clock.clone(), Some(overview)),
        None => PasskeyRoutes::unavailable(assembly.clock.clone(), Some(overview)),
    });
    let routes = Arc::new(
        super::tui_http::TuiRoutes::new(
            principals,
            ctx.app_root.clone(),
            options
                .working_dir
                .clone()
                .unwrap_or_else(|| ctx.cwd.clone()),
            store.store.clone(),
            routes,
            handoff,
        )
        .with_runtime(
            registry.clone(),
            ctx.executable.clone(),
            cancel,
            notifier.clone(),
        ),
    );
    Ok((
        Arc::new(app.with_additional_routes(routes)),
        store.store.clone(),
        notifier,
    ))
}

fn sweep_native_state(
    app_root: &std::path::Path,
    store: &dyn noko_session::SessionStore,
) -> Result<usize, String> {
    noko_adapter::sweep_native_state(&app_root.join("native-state"), |session| {
        match store.load(session) {
            Ok(snapshot) => Ok(snapshot.status.is_terminal()),
            Err(noko_session::StoreError::NotFound) => Ok(true),
            Err(error) => {
                eprintln!("skipping native state cleanup: session lookup failed: {error}");
                Ok(false)
            }
        }
    })
}

#[cfg(test)]
#[path = "native_state_tests.rs"]
mod native_state_tests;

pub(super) fn new_identity(name: &str) -> Result<ServerIdentity, String> {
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
