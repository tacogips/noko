//! Host-provisioned workflow and command grants.
use super::*;

/// Explicit authority assigned to a validated workflow by the server owner.
#[derive(Clone, Default)]
pub struct WorkflowGrants {
    pub kv_scopes: BTreeSet<String>,
    pub cache_scopes: BTreeSet<String>,
    pub maintenance_cache_ids: BTreeSet<String>,
    pub memories: BTreeSet<String>,
    /// Host-provisioned owner, bot and exact persona memory scope.
    pub persona_memory: Option<PersonaMemoryAuthority>,
    /// Host policy for authenticated inbound persona routing.
    pub persona_router: Option<PersonaRouterAuthority>,
    /// Exact host-provisioned reply authority for one inbound receipt.
    pub chat_reply: Option<ChatReplyAuthority>,
    pub caller_ceiling: ScopeSet,
    /// Durable registry authority to deactivate the bound mutable workflow.
    pub routine_deactivation: Option<Arc<noko_registry::service::RegistryService>>,
    /// Host-provisioned workflow operations authority for this launch.
    pub workflow_ops: Option<crate::workflow_ops::WorkflowOpsGrant>,
    /// Exact catalog-bound Git commit authority.
    pub git_commit: Option<GitCommitGrant>,
    /// An operator's opt-in commit and push authority for a local run.
    pub local_git: Option<LocalGitGrant>,
    /// Explicitly admitted transport; absent by default.
    pub git_transport: Option<GitTransportGrant>,
    /// Trusted fresh apply policy for this exact invocation.
    pub workflow_apply: Option<Arc<crate::workflow_ops::ApplyHostResources>>,
    /// Explicit host authority for authored command execution.
    pub command: Option<CommandGrant>,
    /// Host-owned transcription provider and admitted artifact references.
    pub speech: Option<SpeechGrant>,
    /// Host-owned speech synthesis authority.
    pub media: Option<MediaGrant>,
    /// Host-owned Home Assistant endpoint, credential, and explicit grants.
    pub home_assistant: Option<HomeAssistantGrant>,
    /// Exact vendor grants provisioned by the host.
    pub sdk_workers: BTreeMap<sdk_worker::SdkWorkerKind, sdk_worker::SdkWorkerGrant>,
    /// Host-owned TypeSafe decision authority.
    pub typesafe: Option<typesafe_binding::TypeSafeGrant>,
    /// Host-owned OpenRouter decision authority.
    pub openrouter_decisions: Option<openrouter_decisions_binding::OpenRouterDecisionsGrant>,
}

/// Explicit host-provisioned transport resources for one owner and catalog revision.
#[derive(Clone)]
pub struct GitTransportGrant {
    pub owner: String,
    pub workflow: String,
    pub source: noko_workflow::model::WorkflowSourcePin,
    pub host: Arc<noko_adapter::git_transport_host::GitTransportHost>,
    pub repository: noko_adapter::git_transport_host::VerifiedTransportRepositoryGrant,
}

/// Policy assigned by the host to one workflow and origin.
#[derive(Clone)]
pub struct CommandGrant {
    pub executables: BTreeSet<PathBuf>,
    pub working_roots: Vec<PathBuf>,
    pub base_directory: PathBuf,
    pub env_allowlist: BTreeSet<String>,
    pub allow_templated_arguments: bool,
    pub timeout_ceiling: Duration,
    pub weight: u8,
}

/// Shared host-owned command execution and admission resources.
pub struct CommandPorts {
    #[cfg(all(test, unix))]
    pub(super) media_runner: Option<Arc<dyn super::media::container::MediaContainerRunner>>,
    pub runner: Arc<dyn noko_procrun::ProcessRunner>,
    pub pool: Arc<noko_sandbox::AdmissionPool>,
    pub lifecycle: Arc<CommandLifecycle>,
}
