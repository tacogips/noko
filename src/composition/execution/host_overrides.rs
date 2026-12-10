//! Host-owned options for local launches.
use std::{collections::BTreeMap, time::Duration};

#[derive(Default, Clone)]
pub(crate) struct HostOverrides {
    /// Operator opt-in git commit and push authority; off by default.
    pub git: super::git_grant::GitOptIn,
    pub tool_kind_grants:
        BTreeMap<noko_workflow::model::NodeId, noko_adapter::agent_routes::ToolKindGrant>,
    /// Receives composed prompts instead of vendor agents.
    #[cfg(test)]
    pub agent_replacement: Option<std::sync::Arc<dyn noko_runner::dispatch::MonitoredNodeAdapter>>,
    /// Lets run-smoke compose prompts for a graph that local publication rejects.
    #[cfg(test)]
    pub skip_publication_precheck: bool,
    #[cfg(test)]
    pub agent_test_executor: Option<std::sync::Arc<dyn noko_ai_agents::executor::Executor>>,
    pub library_events: Option<noko_runner::library_events::LibraryEvents>,
    /// Trusted host reservation for a single ACP session.
    pub acp_session_token_limit: Option<u64>,
    pub handoff_registrar:
        Option<std::sync::Arc<dyn noko_ai_agents::driver::acp_external::handoff::HandoffRegistrar>>,
    /// Listener-owned plugin invocation authority for per-request assemblies.
    pub serve_plugins: Option<ServePlugins>,
    /// Host-provisioned one-shot brokers; workflow inputs cannot supply these.
    #[cfg(target_os = "linux")]
    pub linux_brokers: BTreeMap<
        noko_workflow::model::NodeId,
        std::sync::Arc<noko_server::builtin_execution::LinuxNodeBroker>,
    >,
    #[cfg(test)]
    pub native_test_runner: Option<std::sync::Arc<dyn noko_procrun::ProcessRunner>>,
    #[cfg(test)]
    pub container_inventory_runner: Option<std::sync::Arc<dyn noko_procrun::ProcessRunner>>,
    #[cfg(test)]
    pub native_observed_paths: Option<std::sync::Arc<std::sync::Mutex<Vec<std::path::PathBuf>>>>,
    pub inbound: Option<InboundGrant>,
    /// Host-admitted media inputs, keyed by the sole authorized recipient node.
    #[cfg(test)]
    pub media_test_grant: Option<noko_server::builtin_execution::MediaGrant>,
    pub media_artifact_workflow: Option<(String, noko_workflow::model::WorkflowId)>,
    pub media_artifacts: BTreeMap<
        noko_workflow::model::NodeId,
        Vec<noko_server::builtin_execution::MediaArtifactReference>,
    >,
    pub env: BTreeMap<String, String>,
    pub node_config: Option<serde_json::Value>,
    pub prompt_variant: Option<String>,
    pub agent_resume: Option<AgentResume>,
    pub sandbox: Option<SandboxAssertion>,
    pub sandbox_timeout: Option<Duration>,
    pub plugin_bins: PluginBinPolicy,
}

/// Simulates the image probe while asserting the command selected by composition.
#[cfg(test)]
pub(crate) struct FixtureImageProbe;

#[cfg(test)]
impl noko_procrun::ProcessRunner for FixtureImageProbe {
    fn run<'a>(
        &'a self,
        spec: noko_procrun::CommandSpec,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        // Every probe names its engine and inherits nothing.
        assert!(!spec.inherit_env);
        let (engine, command) = spec.args.split_at(spec.args.len().saturating_sub(3));
        assert_eq!(command, ["image", "inspect", "fixture:latest"]);
        assert!(
            engine == ["--host=unix:///var/run/docker.sock"] || engine == ["--remote=false"],
            "{engine:?}"
        );
        Box::pin(async { Ok(noko_procrun::RunResult::default()) })
    }
}
#[derive(Clone)]
pub(crate) struct ServePlugins {
    pub registry: noko_plugin::invocation::PluginInvocationRegistry,
    pub api_url: Option<url::Url>,
}
#[derive(Default, Clone)]
pub(crate) struct AgentResume {
    pub execution: Option<String>,
    pub session: Option<String>,
    pub target_step: Option<String>,
}
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum SandboxAssertion {
    Auto,
    Seatbelt,
    Bubblewrap,
}
#[derive(Default, Clone)]
pub(crate) struct PluginBinPolicy {
    pub allow: Vec<String>,
    pub deny: Vec<String>,
    pub max_tier: Option<String>,
}

#[derive(Clone, Default)]
pub(crate) struct InboundGrant {
    pub persona_router: Option<noko_server::builtin_execution::PersonaRouterAuthority>,
    pub chat_reply: Option<noko_server::builtin_execution::ChatReplyAuthority>,
}
