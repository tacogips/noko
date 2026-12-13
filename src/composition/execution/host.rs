//! Shared local host capabilities.
use super::{build::BuildError, container};
use crate::composition::{Composition, media};
use noko_adapter::agent_routes::AgentRouteHost;
use noko_ai_agents::driver::dispatch::MultiVendorExecutor;
use noko_clock::Clock;
use noko_graphql::execution::ExecutionRejection;
use noko_plugin::{lifecycle::PluginAdmission, manifest::Platform, registry::PluginStore};
use noko_sandbox::{ContainerInventory, ContainerRegistryStore, HostPaths};
use noko_server::builtin_execution::{MediaGrant, WorkflowGrants};
use noko_workflow::model::WorkflowId;
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct UnboundNative;
impl noko_runner::dispatch::MonitoredStdioExecutor for UnboundNative {
    fn execute_stdio_monitored<'a>(
        &'a self,
        _: &'a noko_session::NodePayload,
        _: &'a noko_runner::dispatch::AttemptExecutionContext,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async {
            Err(noko_session::AdapterError(
                "native node is not bound".into(),
            ))
        })
    }
}

/// Authorize the run's working directory as the workspace of fanout change
/// evidence, as Riela binds `fanoutWorkspaceRoot` to it.
pub(crate) fn bind_fanout_workspace(
    driver: &mut noko_runner::runner::dispatch::MonitoredDriver,
    root: &std::path::Path,
) {
    driver.output = Arc::new(noko_runner::runner::dispatch::FanoutWorkspaceOutput {
        root: root.to_path_buf(),
        inner: driver.output.clone(),
    });
}

pub(crate) fn monitored_routes_with_native(
    source: &noko_server::builtin_execution::AgentRouteSource,
    workflow: &noko_workflow::model::AuthoredWorkflow,
    payloads: &noko_workflow::validate::NodePayloads,
    clock: Arc<dyn Clock>,
    receipt: Arc<dyn noko_runner::dispatch::BackendEventReceipt>,
) -> Result<noko_runner::runner::dispatch::MonitoredDriver, ExecutionRejection> {
    use noko_runner::runner::dispatch::{MonitoredConfig, MonitoredKind};
    let mut driver = noko_server::builtin_execution::monitored_routes(
        source, workflow, payloads, clock, receipt,
    )?;
    // Materialized agent nodes are registry references. Resolve their authored
    // watchdog policies here because the generic route builder uses defaults.
    for node in workflow.nodes.iter().chain(&workflow.node_registry) {
        if !matches!(&node.kind, noko_workflow::model::NodeKind::Registry(r) if r.plugin.is_none())
        {
            continue;
        }
        let Some(config) = driver.nodes.get_mut(&node.id) else {
            continue;
        };
        let mut policies = workflow
            .steps
            .iter()
            .flatten()
            .filter(|step| step.node_id == node.id)
            .map(|step| {
                noko_workflow::model::policy::resolve_stall_recovery(
                    workflow.defaults.stall_recovery.as_ref(),
                    node.stall_recovery.as_ref(),
                    step.stall_recovery.as_ref(),
                    None,
                )
            });
        if let Some(policy) = policies.next() {
            if policies.any(|other| other != policy) {
                return Err(ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "Different watchdog policies for a shared node are unsupported".into(),
                });
            }
            config.stall = policy;
        } else {
            config.stall = noko_workflow::model::policy::resolve_stall_recovery(
                workflow.defaults.stall_recovery.as_ref(),
                node.stall_recovery.as_ref(),
                None,
                None,
            );
        }
    }
    for node in workflow.nodes.iter().chain(&workflow.node_registry) {
        let Some(payload) = payloads.get(&node.id) else {
            continue;
        };
        let native = payload.get("nodeType").and_then(serde_json::Value::as_str)
            == Some("container")
            || (payload.get("nodeType").and_then(serde_json::Value::as_str) == Some("command")
                && payload
                    .pointer("/sandbox/backend")
                    .and_then(serde_json::Value::as_str)
                    == Some("container"));
        if native {
            driver
                .nodes
                .entry(node.id.clone())
                .or_insert_with(|| MonitoredConfig {
                    kind: MonitoredKind::Stdio {
                        executor: Arc::new(UnboundNative),
                        policies: Default::default(),
                        policy_input: Default::default(),
                    },
                    payload: noko_session::NodePayload {
                        input: payload.clone(),
                        tool_policy: noko_session::ToolPolicy {
                            preset: noko_session::ToolPolicyPreset::Default,
                        },
                    },
                    stall: noko_workflow::model::policy::resolve_stall_recovery(
                        None, None, None, None,
                    ),
                    deadline: None,
                    teardown_timeout: Duration::from_secs(1),
                });
        }
    }
    Ok(driver)
}

pub(crate) fn plugin_admission(home: &Path) -> Result<PluginAdmission, ExecutionRejection> {
    plugin_admission_at(&home.join(".config/noko/config.toml"))
}

pub(crate) fn plugin_admission_for(
    ctx: &Composition,
) -> Result<PluginAdmission, ExecutionRejection> {
    plugin_admission_at(&ctx.config_location().path)
}

pub(crate) fn plugin_admission_at(
    config_path: &Path,
) -> Result<PluginAdmission, ExecutionRejection> {
    let invalid = |message: String| ExecutionRejection {
        code: "INVALID_EXECUTION".into(),
        message,
    };
    let platform = match (std::env::consts::OS, std::env::consts::ARCH) {
        ("macos", "aarch64") => Platform::DarwinArm64,
        ("macos", "x86_64") => Platform::DarwinX64,
        ("linux", "aarch64") => Platform::LinuxArm64,
        ("linux", "x86_64") => Platform::LinuxX64,
        _ => return Err(invalid("unsupported platform".into())),
    };
    let version = semver::Version::parse(noko_buildinfo::build_info().version)
        .map_err(|e| invalid(e.to_string()))?;
    let directory = crate::composition::plugin::binary_directory_at(config_path)
        .map_err(|e| invalid(e.to_owned()))?;
    PluginAdmission::new(platform, version, directory.as_deref())
        .map_err(|e| invalid(e.to_string()))
}
pub(crate) fn plugin_stores(
    ctx: &Composition,
    working_dir: &Path,
) -> Result<Vec<Arc<PluginStore>>, BuildError> {
    let mut roots = vec![
        ctx.home.join(".noko/plugins"),
        working_dir.join(".noko/plugins"),
    ];
    roots.sort();
    roots.dedup();
    roots
        .into_iter()
        .filter(|root| crate::commands::plugin::store_exists(root))
        .map(|root| {
            PluginStore::open(&root)
                .map(Arc::new)
                .map_err(|e| BuildError::Usage(e.to_string()))
        })
        .collect()
}
struct ParityAgentExecutor {
    inner: MultiVendorExecutor,
    overrides: noko_ai_agents::parity_overrides::ParityOverrides,
    rejected: Vec<(noko_ai_agents::core::Vendor, String)>,
    sandboxed: bool,
}

impl noko_ai_agents::executor::Executor for ParityAgentExecutor {
    fn open_session(
        &self,
        mut config: noko_ai_agents::core::SessionConfig,
        client: Arc<dyn noko_ai_agents::executor::ClientHandle>,
    ) -> noko_ai_agents::executor::BoxFuture<
        '_,
        Result<Box<dyn noko_ai_agents::executor::Session>, noko_ai_agents::core::AgentError>,
    > {
        use noko_ai_agents::core::Vendor;
        if self.sandboxed
            && !matches!(
                config.vendor,
                Vendor::CursorAcp | Vendor::KiroAcp | Vendor::MuseAcp | Vendor::OpenCodeAcp
            )
        {
            return Box::pin(async {
                Err(noko_ai_agents::core::AgentError::InvalidParams(
                    "sandboxed backend unavailable".into(),
                ))
            });
        }
        if self.sandboxed
            && match config.vendor {
                Vendor::CursorAcp => self.overrides.cursor().is_none(),
                Vendor::KiroAcp => self.overrides.kiro().is_none(),
                Vendor::MuseAcp => self.overrides.muse().is_none(),
                Vendor::OpenCodeAcp => self.overrides.opencode().is_none(),
                _ => true,
            }
        {
            return Box::pin(async {
                Err(noko_ai_agents::core::AgentError::InvalidParams(
                    "sandboxed launcher unavailable".into(),
                ))
            });
        }
        if let Some((_, reason)) = self
            .rejected
            .iter()
            .find(|(vendor, _)| *vendor == config.vendor)
        {
            let reason = reason.clone();
            return Box::pin(async move {
                Err(noko_ai_agents::core::AgentError::InvalidParams(reason))
            });
        }
        let launcher = match config.vendor {
            Vendor::CursorAcp => self.overrides.cursor(),
            Vendor::KiroAcp => self.overrides.kiro(),
            Vendor::MuseAcp => self.overrides.muse(),
            Vendor::OpenCodeAcp => self.overrides.opencode(),
            Vendor::PiRpc => self.overrides.pi(),
            _ => None,
        };
        let parity_launcher = launcher.is_some();
        if let Some(launcher) = launcher.filter(|_| !self.sandboxed) {
            config.working_dir = Some(launcher.working_dir.clone());
        }
        Box::pin(async move {
            let result = self.inner.open_session(config, client).await;
            if parity_launcher
                && let Err(noko_ai_agents::core::AgentError::InvalidParams(reason)) = &result
            {
                let diagnostic = match reason.as_str() {
                    "unsupported ACP session options" => "unsupported session options",
                    "ACP backend mismatch" => "backend mismatch",
                    "OpenCode ACP model is not granted" => "model is not granted",
                    "unsupported ACP protocol version" => "unsupported protocol version",
                    "invalid ACP model" => "invalid model",
                    _ => "invalid parameters",
                };
                eprintln!("parity agent configuration rejected: {diagnostic}");
            }
            result
        })
    }
}

fn parity_agent_executor(
    ctx: &Composition,
    clock: Arc<dyn Clock>,
    profile: Option<noko_ai_agents::driver::acp_external::SeatbeltProfile>,
    sandbox_cwd: Option<&Path>,
    token_limit: Option<u64>,
    registrar: Option<Arc<dyn noko_ai_agents::driver::acp_external::handoff::HandoffRegistrar>>,
) -> Arc<dyn noko_ai_agents::executor::Executor> {
    use noko_ai_agents::driver::{
        acp_external::{AcpBackend, ConfinedAcpExecutor},
        pi_rpc::ConfinedPiExecutor,
    };
    let mut executor = MultiVendorExecutor::with_default_transport(clock.clone());
    if let Some(limit) = token_limit {
        executor = executor.with_acp_session_token_limit(limit);
    }
    let overrides = ctx.parity_overrides.clone();
    let mut rejected = Vec::new();
    for (backend, launcher) in [
        (AcpBackend::Cursor, overrides.cursor()),
        (AcpBackend::Kiro, overrides.kiro()),
        (AcpBackend::Muse, overrides.muse()),
        (AcpBackend::OpenCode, overrides.opencode()),
    ] {
        if let Some(launcher) = launcher {
            let name = match backend {
                AcpBackend::Cursor => "cursor",
                AcpBackend::Kiro => "kiro",
                AcpBackend::Muse => "muse",
                AcpBackend::OpenCode => "opencode",
            };
            let vendor = match backend {
                AcpBackend::Cursor => noko_ai_agents::core::Vendor::CursorAcp,
                AcpBackend::Kiro => noko_ai_agents::core::Vendor::KiroAcp,
                AcpBackend::Muse => noko_ai_agents::core::Vendor::MuseAcp,
                AcpBackend::OpenCode => noko_ai_agents::core::Vendor::OpenCodeAcp,
            };
            if !launcher.working_dir.is_dir()
                || !noko_server::builtin_execution::sdk_worker::safe_acp_launcher(
                    &launcher.launcher,
                )
            {
                rejected.push((
                    vendor,
                    format!(
                        "parity {name} launcher rejected: unsafe launcher or working directory"
                    ),
                ));
                continue;
            }
            let Ok(driver) = ConfinedAcpExecutor::new(
                backend,
                launcher.launcher.clone(),
                sandbox_cwd.unwrap_or(&launcher.working_dir).to_path_buf(),
                clock.clone(),
            ) else {
                rejected.push((
                    vendor,
                    format!("parity {name} launcher rejected: invalid executor configuration"),
                ));
                continue;
            };
            let driver = if let Some(profile) = &profile {
                driver.with_seatbelt_profile(profile.clone())
            } else {
                driver
            };
            let driver = if !matches!(backend, AcpBackend::Kiro)
                && let Some(registrar) = &registrar
            {
                driver.with_handoff_registrar(registrar.clone())
            } else {
                driver
            };
            executor = match backend {
                AcpBackend::Cursor => executor.with_cursor_acp_launcher(driver),
                AcpBackend::Kiro => executor.with_kiro_acp_launcher(driver),
                AcpBackend::Muse => executor.with_muse_acp_launcher(driver),
                AcpBackend::OpenCode => executor.with_opencode_acp_launcher(driver),
            };
        }
    }
    if let Some(launcher) = overrides.pi() {
        if launcher.working_dir.is_dir()
            && noko_server::builtin_execution::sdk_worker::safe_acp_launcher(&launcher.launcher)
        {
            match ConfinedPiExecutor::new(
                launcher.launcher.clone(),
                launcher.working_dir.clone(),
                clock,
            ) {
                Ok(driver) => executor = executor.with_pi_rpc_launcher(driver),
                Err(_) => rejected.push((
                    noko_ai_agents::core::Vendor::PiRpc,
                    "parity pi launcher rejected: invalid executor configuration".into(),
                )),
            }
        } else {
            rejected.push((
                noko_ai_agents::core::Vendor::PiRpc,
                "parity pi launcher rejected: unsafe launcher or working directory".into(),
            ));
        }
    }
    Arc::new(ParityAgentExecutor {
        inner: executor,
        overrides,
        rejected,
        sandboxed: profile.is_some(),
    })
}

pub(crate) fn agent_route_host(
    ctx: &Composition,
    working_dir: PathBuf,
    clock: Arc<dyn Clock>,
    resume_vendor_session: Option<(noko_workflow::model::NodeId, String)>,
    token_limit: Option<u64>,
) -> Arc<AgentRouteHost> {
    Arc::new(AgentRouteHost {
        executor: parity_agent_executor(ctx, clock.clone(), None, None, token_limit, None),
        env: ctx.env.clone(),
        working_dir,
        clock,
        default_deadline: Duration::from_secs(1800),
        cleanup_timeout: Duration::from_secs(10),
        teardown_timeout: Duration::from_secs(10),
        resume_vendor_session,
        tool_kind_grants: Default::default(),
        sessions: Default::default(),
    })
}
pub(crate) fn sandboxed_agent_route_host(
    ctx: &Composition,
    working_dir: PathBuf,
    clock: Arc<dyn Clock>,
    resume_vendor_session: Option<(noko_workflow::model::NodeId, String)>,
    profile: noko_ai_agents::driver::acp_external::SeatbeltProfile,
    token_limit: Option<u64>,
    registrar: Option<Arc<dyn noko_ai_agents::driver::acp_external::handoff::HandoffRegistrar>>,
) -> Arc<AgentRouteHost> {
    Arc::new(AgentRouteHost {
        executor: parity_agent_executor(
            ctx,
            clock.clone(),
            Some(profile),
            Some(&working_dir),
            token_limit,
            registrar,
        ),
        env: ctx.env.clone(),
        working_dir,
        clock,
        default_deadline: Duration::from_secs(1800),
        cleanup_timeout: Duration::from_secs(10),
        teardown_timeout: Duration::from_secs(10),
        resume_vendor_session,
        tool_kind_grants: Default::default(),
        sessions: Default::default(),
    })
}
pub(crate) async fn container_inventory(ctx: &Composition) -> ContainerInventory {
    match ContainerRegistryStore::open(&ctx.app_root) {
        Ok(store) => container::inventory(ctx, &store, None, CancellationToken::new()).await,
        Err(_) => ContainerInventory::default(),
    }
}
pub(crate) async fn grants(
    ctx: &Composition,
    inventory: &ContainerInventory,
    origin: String,
    id: WorkflowId,
    artifact_root: &Path,
    needs_decisions: bool,
) -> Result<BTreeMap<(String, WorkflowId), WorkflowGrants>, BuildError> {
    let overrides = &ctx.parity_overrides;
    let mut grant = WorkflowGrants::default();
    if let Some(cursor) = crate::composition::grants::cursor_grant(&ctx.app_root, id.clone()) {
        grant.sdk_workers.insert(
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Cursor,
            cursor,
        );
    }
    if let Some(kiro) = crate::composition::grants::kiro_grant(&ctx.app_root, id.clone()) {
        grant.sdk_workers.insert(
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Kiro,
            kiro,
        );
    }
    if let Some(muse) = crate::composition::grants::muse_grant(&ctx.app_root, id.clone()) {
        grant.sdk_workers.insert(
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Muse,
            muse,
        );
    }
    let kinko_executable = ctx.env.get("PATH").and_then(|paths| {
        std::env::split_paths(paths)
            .filter(|dir| dir.is_absolute())
            .map(|dir| dir.join("kinko"))
            .find(|path| path.is_file())
    });
    let opencode_kinko = kinko_executable.map(|executable| {
        noko_kinko::KinkoClient::new(executable, Arc::new(noko_procrun::SystemProcessRunner))
    });
    if let Some(opencode) = crate::composition::grants::opencode_grant(
        &ctx.app_root,
        id.clone(),
        opencode_kinko.as_ref(),
    )
    .await
    {
        grant.sdk_workers.insert(
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::OpenCode,
            opencode,
        );
    }
    if let Some(pi) =
        crate::composition::grants::pi_grant(&ctx.app_root, id.clone(), opencode_kinko.as_ref())
            .await
    {
        grant.sdk_workers.insert(
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Pi,
            pi,
        );
    }
    for (kind, launcher) in [
        (
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Cursor,
            overrides.cursor(),
        ),
        (
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Kiro,
            overrides.kiro(),
        ),
        (
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Muse,
            overrides.muse(),
        ),
        (
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::OpenCode,
            overrides.opencode(),
        ),
        (
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Pi,
            overrides.pi(),
        ),
    ] {
        if let Some(launcher) = launcher {
            let worker = crate::composition::grants::parity_worker_grant(
                &ctx.app_root,
                id.clone(),
                kind,
                launcher,
            )
            .ok_or_else(|| BuildError::Usage("invalid parity launcher grant".into()))?;
            grant.sdk_workers.insert(kind, worker);
        }
    }
    if needs_decisions {
        let providers = noko_modelcatalog::FileProviderRegistry::open(&ctx.app_root)
            .and_then(|registry| registry.list())
            .map_err(|e| BuildError::Usage(e.to_string()))?;
        let (typesafe, openrouter) = decision_providers(&providers)?;
        if typesafe.is_some() || openrouter.is_some() {
            let executable = ctx.env.get("PATH").and_then(|paths| {
                std::env::split_paths(paths)
                    .filter(|dir| dir.is_absolute())
                    .map(|dir| dir.join("kinko"))
                    .find(|path| path.is_file())
            });
            if let Some(executable) = executable {
                let kinko = noko_kinko::KinkoClient::new(
                    executable,
                    Arc::new(noko_procrun::SystemProcessRunner),
                );
                if let Some(provider) = typesafe {
                    grant.typesafe = crate::composition::grants::typesafe_grant(
                        provider,
                        &kinko,
                        100,
                        Duration::from_secs(120),
                        CancellationToken::new(),
                    )
                    .await;
                }
                if let Some(provider) = openrouter {
                    grant.openrouter_decisions =
                        crate::composition::grants::openrouter_decisions_grant(
                            provider,
                            &kinko,
                            100,
                            Duration::from_secs(120),
                            CancellationToken::new(),
                            overrides,
                        )
                        .await;
                }
            }
        }
    }
    let host = HostPaths {
        app_root: ctx.app_root.clone(),
        owner_home: ctx.home.clone(),
        state_dir: artifact_root.to_owned(),
    };
    if let Some(tool) = media::media_tools(ctx, inventory, host).await {
        let path = artifact_root.join("media");
        noko_fsafe::ensure_private_dir(&path, &Default::default())
            .map_err(|e| BuildError::Usage(e.to_string()))?;
        let output_root = path
            .canonicalize()
            .map_err(|e| BuildError::Usage(e.to_string()))?;
        grant.media = Some(MediaGrant {
            output_root,
            max_input_bytes: 25_000_000,
            artifacts: BTreeMap::new(),
            providers: BTreeMap::new(),
            apple: None,
            command: None,
            tools: Some(tool),
            default_provider: None,
            timeout: Duration::from_secs(300),
        });
    }
    Ok(BTreeMap::from([((origin, id), grant)]))
}

fn decision_providers(
    providers: &[noko_modelcatalog::ProviderInstance],
) -> Result<
    (
        Option<&noko_modelcatalog::ProviderInstance>,
        Option<&noko_modelcatalog::ProviderInstance>,
    ),
    BuildError,
> {
    use noko_modelcatalog::{DecisionEngine, ProviderKind};
    let mut typesafe = None;
    let mut openrouter = None;
    for provider in providers {
        let ProviderKind::DecisionEngine { engine, .. } = &provider.kind else {
            continue;
        };
        let (slot, name) = match engine {
            DecisionEngine::TypeSafe => (&mut typesafe, "TypeSafe"),
            DecisionEngine::OpenRouterDecisions => (&mut openrouter, "OpenRouter Decisions"),
        };
        if slot.replace(provider).is_some() {
            return Err(BuildError::Usage(format!(
                "multiple {name} providers configured"
            )));
        }
    }
    Ok((typesafe, openrouter))
}

/// Apply the host-authenticated inbound grant only to the selected workflow.
pub(crate) async fn grants_with_inbound(
    ctx: &Composition,
    inventory: &ContainerInventory,
    origin: String,
    id: WorkflowId,
    artifact_root: &Path,
    needs_decisions: bool,
    inbound: Option<&super::host_overrides::InboundGrant>,
) -> Result<BTreeMap<(String, WorkflowId), WorkflowGrants>, BuildError> {
    let mut grants = grants(
        ctx,
        inventory,
        origin.clone(),
        id.clone(),
        artifact_root,
        needs_decisions,
    )
    .await?;
    if let Some(grant) = grants.get_mut(&(origin, id)) {
        grant.persona_router = inbound.and_then(|value| value.persona_router.clone());
        grant.chat_reply = inbound.and_then(|value| value.chat_reply.clone());
        if grant.persona_router.is_some() {
            grant.caller_ceiling = noko_plugin::invocation::ScopeSet::new(
                grant
                    .caller_ceiling
                    .iter()
                    .chain(["noko/chat-persona-router"]),
            )
            .map_err(|_| BuildError::Usage("Invalid inbound authority".into()))?;
        }
        if grant.chat_reply.is_some() {
            grant.caller_ceiling = noko_plugin::invocation::ScopeSet::new(
                grant
                    .caller_ceiling
                    .iter()
                    .chain(["noko/chat-reply-worker"]),
            )
            .map_err(|_| BuildError::Usage("Invalid inbound authority".into()))?;
        }
    }
    Ok(grants)
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_modelcatalog::{
        DecisionEngine, EnvVarName, ExecutionBackend, ProviderId, ProviderInstance, ProviderKind,
    };

    #[tokio::test]
    async fn sandboxed_executor_rejects_native_drivers() {
        use noko_ai_agents::{
            core::{
                AuthCoordinationPolicy, ChildEnvironment, PermissionDecision, PermissionMode,
                PermissionPrompt, RetryPolicy, SessionConfig, Vendor,
            },
            executor::{BoxFuture, ClientHandle},
        };
        struct Client;
        impl ClientHandle for Client {
            fn request_permission(
                &self,
                _: tokio_util::sync::CancellationToken,
                _: PermissionPrompt,
            ) -> BoxFuture<'_, PermissionDecision> {
                Box::pin(async { PermissionDecision::Cancelled })
            }
        }
        let temp = tempfile::tempdir().unwrap();
        let ctx = Composition::from_parts(
            Default::default(),
            Default::default(),
            temp.path().into(),
            temp.path().into(),
            temp.path().into(),
            temp.path().join("noko"),
        );
        let profile = Arc::new(|| Ok((String::new(), false)));
        let executor = parity_agent_executor(
            &ctx,
            Arc::new(noko_clock::SystemClock),
            Some(profile),
            Some(temp.path()),
            None,
            None,
        );
        for vendor in [Vendor::ClaudeCode, Vendor::Codex] {
            let config = SessionConfig {
                vendor,
                protocol_version: "1.0".into(),
                model: None,
                system_prompt: None,
                working_dir: None,
                executable: None,
                arguments: vec![],
                env: Default::default(),
                extra_env: ChildEnvironment::new(),
                base_url: None,
                provider_name: None,
                api_key_env: None,
                effort: None,
                web_search: false,
                tool_policy_preset: None,
                permissions: PermissionMode::Ask,
                mcp_servers: vec![],
                vendor_session_id: None,
                session_reuse: false,
                retry: RetryPolicy {
                    max_attempts: 1,
                    initial_delay_ms: 0,
                    max_delay_ms: 0,
                },
                cursor_api: None,
                codex_auth_coordination: AuthCoordinationPolicy::default(),
            };
            assert!(
                matches!(executor.open_session(config, Arc::new(Client)).await,
                Err(noko_ai_agents::core::AgentError::InvalidParams(reason)) if reason == "sandboxed backend unavailable")
            );
        }
    }

    #[test]
    fn duplicate_decision_providers_fail_closed() {
        for (engine, driver, expected) in [
            (
                DecisionEngine::TypeSafe,
                ExecutionBackend::TypeSafe,
                "multiple TypeSafe providers configured",
            ),
            (
                DecisionEngine::OpenRouterDecisions,
                ExecutionBackend::OpenRouter,
                "multiple OpenRouter Decisions providers configured",
            ),
        ] {
            let provider = |id| ProviderInstance {
                label: None,
                id: ProviderId::parse(id).unwrap(),
                driver,
                kind: ProviderKind::DecisionEngine {
                    engine,
                    question_kinds: vec!["Noul".into()],
                    api_key_env: EnvVarName::parse("TEST_KEY").unwrap(),
                },
                env: vec![],
                custom_models: vec![],
            };
            let error = decision_providers(&[provider("first"), provider("second")]).unwrap_err();
            assert!(matches!(error, BuildError::Usage(message) if message == expected));
        }
    }
}
