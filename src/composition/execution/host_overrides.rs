//! Host-owned options for local launches.
use std::{collections::BTreeMap, time::Duration};

#[derive(Default, Clone)]
pub(crate) struct HostOverrides {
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
    pub native_observed_paths: Option<std::sync::Arc<std::sync::Mutex<Vec<std::path::PathBuf>>>>,
    pub inbound: Option<InboundGrant>,
    pub env: BTreeMap<String, String>,
    pub node_config: Option<serde_json::Value>,
    pub prompt_variant: Option<String>,
    pub agent_resume: Option<AgentResume>,
    pub sandbox: Option<SandboxAssertion>,
    pub sandbox_timeout: Option<Duration>,
    pub plugin_bins: PluginBinPolicy,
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
