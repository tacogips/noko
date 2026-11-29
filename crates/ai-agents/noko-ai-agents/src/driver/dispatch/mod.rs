//! Composition and exhaustive dispatch of supported vendor drivers.
use std::sync::Arc;

use noko_clock::Clock;

use crate::{
    core::{AgentError, SessionConfig, Vendor},
    driver::{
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
    },
    executor::{BoxFuture, ClientHandle, Executor, Session},
};

/// Dispatches each supported vendor to its corresponding driver.
pub struct MultiVendorExecutor {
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
        let driver: &dyn Executor = match config.vendor {
            Vendor::ClaudeCode => &self.claude_code,
            Vendor::Codex => &self.codex,
            Vendor::Cursor => &self.cursor,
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
