//! Host-provisioned text-only SDK workers.

pub mod config;
pub mod output;
pub mod transport;

use noko_ai_agents::core::SecretString;
use noko_workflow::model::WorkflowId;
use std::{collections::BTreeSet, time::Duration};
use url::Url;

/// The vendor is fixed by the canonical catalog ID, never by authored input.
#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub enum SdkWorkerKind {
    Gemini,
    Codex,
    Claude,
    Cursor,
    Kiro,
    Muse,
    OpenCode,
    Pi,
}
impl SdkWorkerKind {
    pub fn from_id(id: &str) -> Option<Self> {
        match id {
            "noko/gemini-sdk-worker" => Some(Self::Gemini),
            "noko/codex-sdk-worker" => Some(Self::Codex),
            "noko/claude-sdk-worker" => Some(Self::Claude),
            "noko/cursor-sdk-worker" => Some(Self::Cursor),
            "noko/kiro-sdk-worker" => Some(Self::Kiro),
            "noko/muse-sdk-worker" => Some(Self::Muse),
            "noko/opencode-sdk-worker" => Some(Self::OpenCode),
            "noko/pi-sdk-worker" => Some(Self::Pi),
            _ => None,
        }
    }
    pub fn id(self) -> &'static str {
        match self {
            Self::Gemini => "noko/gemini-sdk-worker",
            Self::Codex => "noko/codex-sdk-worker",
            Self::Claude => "noko/claude-sdk-worker",
            Self::Cursor => "noko/cursor-sdk-worker",
            Self::Kiro => "noko/kiro-sdk-worker",
            Self::Muse => "noko/muse-sdk-worker",
            Self::OpenCode => "noko/opencode-sdk-worker",
            Self::Pi => "noko/pi-sdk-worker",
        }
    }
    pub fn provider(self) -> &'static str {
        match self {
            Self::Gemini => "gemini",
            Self::Codex => "openai",
            Self::Claude => "anthropic",
            Self::Cursor => "cursor",
            Self::Kiro => "kiro",
            Self::Muse => "muse",
            Self::OpenCode => "opencode",
            Self::Pi => "pi",
        }
    }
    pub fn backend(self) -> &'static str {
        match self {
            Self::Gemini => "officialGeminiSDK",
            Self::Codex => "officialOpenAISDK",
            Self::Claude => "officialAnthropicSDK",
            Self::Cursor => "cursorAcpAgent",
            Self::Kiro => "kiroAcpAgent",
            Self::Muse => "museAcpAgent",
            Self::OpenCode => "opencodeAcpAgent",
            Self::Pi => "piRpcAgent",
        }
    }
}

/// Provisioned exclusively by the trusted host for one workflow and vendor.
#[derive(Clone, Debug)]
pub struct SdkWorkerGrant {
    pub workflow_id: WorkflowId,
    pub kind: SdkWorkerKind,
    /// Host-confined ACP launcher and working directory, never authored.
    pub acp_launcher: Option<(std::path::PathBuf, std::path::PathBuf)>,
    pub credential: SecretString,
    pub base_url: Option<Url>,
    pub models: BTreeSet<String>,
    /// ACP tool kinds explicitly authorized by the operator for OpenCode.
    pub allowed_tool_kinds: BTreeSet<String>,
    pub default_model: String,
    pub timeout: Duration,
    pub max_prompt_bytes: usize,
    pub max_output_bytes: usize,
    pub max_tokens_ceiling: u32,
}
/// A grant validated for an exact workflow and catalog vendor.
pub struct AuthorizedGrant<'a>(&'a SdkWorkerGrant);

impl SdkWorkerGrant {
    /// Provision an ACP-only grant; launcher confinement is the trusted host's responsibility.
    pub fn cursor_acp(
        workflow_id: WorkflowId,
        launcher: std::path::PathBuf,
        cwd: std::path::PathBuf,
        timeout: Duration,
        max_prompt_bytes: usize,
        max_output_bytes: usize,
    ) -> Self {
        Self {
            workflow_id,
            kind: SdkWorkerKind::Cursor,
            acp_launcher: Some((launcher, cwd)),
            credential: SecretString::new(""),
            base_url: None,
            models: BTreeSet::new(),
            allowed_tool_kinds: BTreeSet::new(),
            default_model: String::new(),
            timeout,
            max_prompt_bytes,
            max_output_bytes,
            max_tokens_ceiling: 0,
        }
    }

    /// Provision a Kiro ACP grant with the same confinement policy as Cursor.
    pub fn kiro_acp(
        workflow_id: WorkflowId,
        launcher: std::path::PathBuf,
        cwd: std::path::PathBuf,
        timeout: Duration,
        max_prompt_bytes: usize,
        max_output_bytes: usize,
    ) -> Self {
        let mut grant = Self::cursor_acp(
            workflow_id,
            launcher,
            cwd,
            timeout,
            max_prompt_bytes,
            max_output_bytes,
        );
        grant.kind = SdkWorkerKind::Kiro;
        grant
    }

    /// Provision a Muse ACP grant with a host-confined launcher.
    pub fn muse_acp(
        workflow_id: WorkflowId,
        launcher: std::path::PathBuf,
        cwd: std::path::PathBuf,
        timeout: Duration,
        max_prompt_bytes: usize,
        max_output_bytes: usize,
    ) -> Self {
        let mut grant = Self::cursor_acp(
            workflow_id,
            launcher,
            cwd,
            timeout,
            max_prompt_bytes,
            max_output_bytes,
        );
        grant.kind = SdkWorkerKind::Muse;
        grant
    }

    /// Provision an OpenCode ACP grant with a host-confined launcher.
    pub fn opencode_acp(
        workflow_id: WorkflowId,
        launcher: std::path::PathBuf,
        cwd: std::path::PathBuf,
        timeout: Duration,
        max_prompt_bytes: usize,
        max_output_bytes: usize,
    ) -> Self {
        let mut grant = Self::cursor_acp(
            workflow_id,
            launcher,
            cwd,
            timeout,
            max_prompt_bytes,
            max_output_bytes,
        );
        grant.kind = SdkWorkerKind::OpenCode;
        grant
    }

    /// Provision a pi RPC grant with a host-verified launcher.
    pub fn pi_rpc(
        workflow_id: WorkflowId,
        launcher: std::path::PathBuf,
        cwd: std::path::PathBuf,
        timeout: Duration,
        max_prompt_bytes: usize,
        max_output_bytes: usize,
    ) -> Self {
        let mut grant = Self::cursor_acp(
            workflow_id,
            launcher,
            cwd,
            timeout,
            max_prompt_bytes,
            max_output_bytes,
        );
        grant.kind = SdkWorkerKind::Pi;
        grant
    }

    /// Validate binding and host policy before exposing a grant to contract operations.
    pub fn authorize(
        &self,
        workflow_id: &WorkflowId,
        kind: SdkWorkerKind,
        allow_loopback_http: bool,
    ) -> Option<AuthorizedGrant<'_>> {
        self.authorizes(workflow_id, kind, allow_loopback_http)
            .then_some(AuthorizedGrant(self))
    }

    /// Check the exact host binding and endpoint policy before using this grant.
    pub fn authorizes(
        &self,
        workflow_id: &WorkflowId,
        kind: SdkWorkerKind,
        allow_loopback_http: bool,
    ) -> bool {
        let endpoint_ok = self.base_url.as_ref().is_none_or(|url| {
            url.username().is_empty()
                && url.password().is_none()
                && url.fragment().is_none()
                && url.query().is_none()
                && (url.scheme() == "https"
                    || (allow_loopback_http
                        && url.scheme() == "http"
                        && url.host_str().is_some_and(|h| {
                            h == "localhost"
                                || h.parse::<std::net::IpAddr>()
                                    .is_ok_and(|ip| ip.is_loopback())
                        })))
        });
        &self.workflow_id == workflow_id
            && self.kind == kind
            && endpoint_ok
            && (!matches!(
                kind,
                SdkWorkerKind::Cursor
                    | SdkWorkerKind::Kiro
                    | SdkWorkerKind::Muse
                    | SdkWorkerKind::OpenCode
                    | SdkWorkerKind::Pi
            ) || self.acp_launcher.as_ref().is_some_and(|(launcher, cwd)| {
                launcher.is_absolute()
                    && cwd.is_absolute()
                    && cwd.is_dir()
                    && safe_acp_launcher(launcher)
            }))
            && (if matches!(
                kind,
                SdkWorkerKind::Cursor
                    | SdkWorkerKind::Kiro
                    | SdkWorkerKind::Muse
                    | SdkWorkerKind::OpenCode
                    | SdkWorkerKind::Pi
            ) {
                self.base_url.is_none()
                    && (matches!(kind, SdkWorkerKind::OpenCode | SdkWorkerKind::Pi)
                        || self.credential.expose_secret().is_empty())
                    && !self.default_model.is_empty()
                    && self.models.contains(&self.default_model)
            } else {
                !self.credential.expose_secret().trim().is_empty()
                    && !self.default_model.is_empty()
                    && self.models.contains(&self.default_model)
                    && self.max_tokens_ceiling > 0
            })
            && self.max_prompt_bytes > 0
            && (1..=1_048_576).contains(&self.max_output_bytes)
            && !self.timeout.is_zero()
    }
}

/// Validate an operator-provisioned ACP launcher on disk.
#[cfg(unix)]
pub fn safe_acp_launcher(path: &std::path::Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    let Ok(metadata) = std::fs::symlink_metadata(path) else {
        return false;
    };
    path.canonicalize().is_ok_and(|resolved| resolved == path)
        && metadata.is_file()
        && (metadata.uid() == 0 || metadata.uid() == noko_fsafe::current_euid())
        && metadata.mode() & 0o022 == 0
        && metadata.mode() & 0o111 != 0
}
/// ACP launcher verification is unavailable on non-Unix hosts.
#[cfg(not(unix))]
pub fn safe_acp_launcher(_: &std::path::Path) -> bool {
    false
}

#[cfg(test)]
mod tests;

/// Workflow-bound decorator for the three verified text routes.
pub(super) struct SdkWorkerHost {
    pub workflow_id: WorkflowId,
    pub grants: std::collections::BTreeMap<SdkWorkerKind, SdkWorkerGrant>,
    pub transport: std::sync::Arc<dyn noko_ai_agents::driver::httpturn::StreamingHttpTransport>,
    pub clock: std::sync::Arc<dyn noko_clock::Clock>,
    pub timeout: Duration,
    pub allow_loopback_http: bool,
    pub fallback: std::sync::Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow>,
}

impl noko_adapter::workflow_plugin::BuiltinWorkflow for SdkWorkerHost {
    fn supports_step_timeout(
        &self,
        workflow_id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.supports_step_timeout(workflow_id, target)
    }
    fn step_teardown_verified(
        &self,
        workflow_id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.step_teardown_verified(workflow_id, target)
    }
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a noko_session::PluginExecutionRequest,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        if SdkWorkerKind::from_id(id).is_none() {
            return self.fallback.execute(id, request);
        }
        Box::pin(async {
            Err(noko_session::AdapterError(
                "invalid or unauthorized SDK worker request".into(),
            ))
        })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a noko_session::PluginExecutionRequest,
        authored: noko_session::PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async move {
            let Some(kind) = SdkWorkerKind::from_id(id) else {
                return self
                    .fallback
                    .execute_for_workflow(id, request, authored, workflow_id)
                    .await;
            };
            let invalid =
                || noko_session::AdapterError("invalid or unauthorized SDK worker request".into());
            if workflow_id != &self.workflow_id || request.cancel.is_cancelled() {
                return Err(invalid());
            }
            let grant = self.grants.get(&kind).ok_or_else(invalid)?;
            let authorized = grant
                .authorize(workflow_id, kind, self.allow_loopback_http)
                .ok_or_else(invalid)?;
            let config = config::parse(
                authored.version,
                authored.config.ok_or_else(invalid)?,
                &request.input,
                &authorized,
            )?;
            let output = transport::execute(
                &authorized,
                config,
                self.transport.clone(),
                self.clock.clone(),
                request.cancel.clone(),
                self.timeout,
            )
            .await?;
            Ok(noko_session::NodeOutcome { output })
        })
    }

    fn execute_for_step<'a>(
        &'a self,
        id: &'a str,
        request: &'a noko_session::PluginExecutionRequest,
        authored: noko_session::PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        if SdkWorkerKind::from_id(id).is_none() {
            return self
                .fallback
                .execute_for_step(id, request, authored, context);
        }
        self.execute_for_workflow(id, request, authored, context.workflow_id)
    }
}
