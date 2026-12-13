//! Composition and exhaustive dispatch of supported vendor drivers.
use std::sync::Arc;

use noko_clock::Clock;

use crate::{
    core::{AgentError, SessionConfig, Vendor},
    driver::{
        acp_external::ConfinedAcpExecutor,
        anthropic::AnthropicDriver,
        antigravity::AntigravityDriver,
        claudecode::ClaudeCodeDriver,
        codex::CodexDriver,
        cursor::CursorDriver,
        cursorapi::CursorApiDriver,
        gemini::GeminiDriver,
        httpturn::{HttpxTransport, StreamingHttpTransport},
        openai::OpenAiDriver,
        openrouter::OpenRouterDriver,
        pi_rpc::ConfinedPiExecutor,
    },
    executor::{BoxFuture, ClientHandle, Executor, Session},
};

/// Dispatches each supported vendor to its corresponding driver.
pub struct MultiVendorExecutor {
    acp_session_token_limit: Option<u64>,
    budgeted_session_started: std::sync::atomic::AtomicBool,
    cursor_acp: Option<ConfinedAcpExecutor>,
    kiro_acp: Option<ConfinedAcpExecutor>,
    opencode_acp: Option<ConfinedAcpExecutor>,
    muse_acp: Option<ConfinedAcpExecutor>,
    pi_rpc: Option<ConfinedPiExecutor>,
    claude_code: ClaudeCodeDriver,
    codex: CodexDriver,
    cursor: CursorDriver,
    antigravity: AntigravityDriver,
    cursor_api: CursorApiDriver,
    openai: OpenAiDriver,
    anthropic: AnthropicDriver,
    gemini: GeminiDriver,
    openrouter: OpenRouterDriver,
}

impl MultiVendorExecutor {
    /// Constructs drivers sharing a transport and clock.
    pub fn new(transport: Arc<dyn StreamingHttpTransport>, clock: Arc<dyn Clock>) -> Self {
        Self {
            acp_session_token_limit: None,
            budgeted_session_started: std::sync::atomic::AtomicBool::new(false),
            cursor_acp: None,
            kiro_acp: None,
            opencode_acp: None,
            muse_acp: None,
            pi_rpc: None,
            claude_code: ClaudeCodeDriver,
            codex: CodexDriver::new(clock.clone()),
            cursor: CursorDriver,
            antigravity: AntigravityDriver,
            cursor_api: CursorApiDriver::new(transport.clone(), clock.clone()),
            openai: OpenAiDriver::new(transport.clone(), clock.clone()),
            anthropic: AnthropicDriver::new(transport.clone(), clock.clone()),
            gemini: GeminiDriver::new(transport.clone(), clock.clone()),
            openrouter: OpenRouterDriver::new(transport, clock),
        }
    }

    /// Installs a trusted host-confined Cursor ACP launcher.
    pub fn with_cursor_acp_launcher(mut self, cursor: ConfinedAcpExecutor) -> Self {
        self.cursor_acp = Some(match self.acp_session_token_limit {
            Some(limit) => cursor.with_token_limit(limit),
            None => cursor,
        });
        self
    }

    /// Installs a trusted host-confined Kiro ACP launcher.
    pub fn with_kiro_acp_launcher(mut self, kiro: ConfinedAcpExecutor) -> Self {
        self.kiro_acp = Some(match self.acp_session_token_limit {
            Some(limit) => kiro.with_token_limit(limit),
            None => kiro,
        });
        self
    }

    /// Installs a trusted host-confined OpenCode ACP launcher.
    pub fn with_opencode_acp_launcher(mut self, opencode: ConfinedAcpExecutor) -> Self {
        self.opencode_acp = Some(match self.acp_session_token_limit {
            Some(limit) => opencode.with_token_limit(limit),
            None => opencode,
        });
        self
    }

    /// Installs a trusted host-confined Muse ACP launcher.
    pub fn with_muse_acp_launcher(mut self, muse: ConfinedAcpExecutor) -> Self {
        self.muse_acp = Some(match self.acp_session_token_limit {
            Some(limit) => muse.with_token_limit(limit),
            None => muse,
        });
        self
    }

    /// Restrict this executor to one metered ACP session and its reserved budget.
    /// A second session, an unsupported vendor, or a zero budget is rejected.
    /// Configure this before or after installing confined ACP launchers.
    pub fn with_acp_session_token_limit(mut self, limit: u64) -> Self {
        self.acp_session_token_limit = Some(limit);
        self.cursor_acp = self
            .cursor_acp
            .take()
            .map(|driver| driver.with_token_limit(limit));
        self.kiro_acp = self
            .kiro_acp
            .take()
            .map(|driver| driver.with_token_limit(limit));
        self.opencode_acp = self
            .opencode_acp
            .take()
            .map(|driver| driver.with_token_limit(limit));
        self.muse_acp = self
            .muse_acp
            .take()
            .map(|driver| driver.with_token_limit(limit));
        self
    }

    /// Installs a trusted host-confined pi RPC launcher.
    pub fn with_pi_rpc_launcher(mut self, pi: ConfinedPiExecutor) -> Self {
        self.pi_rpc = Some(pi);
        self
    }

    /// Constructs drivers using the production HTTP transport.
    pub fn with_default_transport(clock: Arc<dyn Clock>) -> Self {
        Self::new(Arc::new(HttpxTransport::new()), clock)
    }
}

impl Executor for MultiVendorExecutor {
    fn open_session(
        &self,
        config: SessionConfig,
        client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        if let Some(limit) = self.acp_session_token_limit {
            if limit == 0
                || !matches!(
                    config.vendor,
                    Vendor::CursorAcp | Vendor::KiroAcp | Vendor::OpenCodeAcp | Vendor::MuseAcp
                )
            {
                return Box::pin(async {
                    Err(AgentError::InvalidParams(
                        "budget requires a positive limit and a confined ACP vendor".into(),
                    ))
                });
            }
            if self
                .budgeted_session_started
                .swap(true, std::sync::atomic::Ordering::AcqRel)
            {
                return Box::pin(async {
                    Err(AgentError::InvalidParams(
                        "budgeted ACP session already started".into(),
                    ))
                });
            }
        }
        let driver: &dyn Executor = match config.vendor {
            Vendor::ClaudeCode => &self.claude_code,
            Vendor::Codex => &self.codex,
            Vendor::Cursor => &self.cursor,
            Vendor::CursorAcp => match &self.cursor_acp {
                Some(driver) => driver,
                None => {
                    return Box::pin(async {
                        Err(AgentError::InvalidParams(
                            "Cursor ACP confinement not configured".into(),
                        ))
                    });
                }
            },
            Vendor::KiroAcp => match &self.kiro_acp {
                Some(driver) => driver,
                None => {
                    return Box::pin(async {
                        Err(AgentError::InvalidParams(
                            "Kiro ACP confinement not configured".into(),
                        ))
                    });
                }
            },
            Vendor::OpenCodeAcp => match &self.opencode_acp {
                Some(driver) => driver,
                None => {
                    return Box::pin(async {
                        Err(AgentError::InvalidParams(
                            "OpenCode ACP confinement not configured".into(),
                        ))
                    });
                }
            },
            Vendor::MuseAcp => match &self.muse_acp {
                Some(driver) => driver,
                None => {
                    return Box::pin(async {
                        Err(AgentError::InvalidParams(
                            "Muse ACP confinement not configured".into(),
                        ))
                    });
                }
            },
            Vendor::PiRpc => match &self.pi_rpc {
                Some(driver) => driver,
                None => {
                    return Box::pin(async {
                        Err(AgentError::InvalidParams(
                            "pi RPC confinement not configured".into(),
                        ))
                    });
                }
            },
            Vendor::Antigravity => &self.antigravity,
            Vendor::CursorApi => &self.cursor_api,
            Vendor::OpenAi => &self.openai,
            Vendor::Anthropic => &self.anthropic,
            Vendor::Gemini => &self.gemini,
            Vendor::OpenRouter => &self.openrouter,
        };
        driver.open_session(config, client)
    }
}
