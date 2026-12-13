use std::{fmt, str::FromStr};

/// Closed catalog of supported agent vendors.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Vendor {
    ClaudeCode,
    Codex,
    Cursor,
    CursorAcp,
    KiroAcp,
    OpenCodeAcp,
    MuseAcp,
    PiRpc,
    Antigravity,
    CursorApi,
    OpenAi,
    Anthropic,
    Gemini,
    OpenRouter,
}

impl Vendor {
    pub const ALL: [Self; 14] = [
        Self::ClaudeCode,
        Self::Codex,
        Self::Cursor,
        Self::CursorAcp,
        Self::KiroAcp,
        Self::OpenCodeAcp,
        Self::MuseAcp,
        Self::PiRpc,
        Self::Antigravity,
        Self::CursorApi,
        Self::OpenAi,
        Self::Anthropic,
        Self::Gemini,
        Self::OpenRouter,
    ];
    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::ClaudeCode => "claude-code",
            Self::Codex => "codex",
            Self::Cursor => "cursor",
            Self::CursorAcp => "cursor-acp",
            Self::KiroAcp => "kiro-acp",
            Self::OpenCodeAcp => "opencode-acp",
            Self::MuseAcp => "muse-acp",
            Self::PiRpc => "pi-rpc",
            Self::Antigravity => "antigravity",
            Self::CursorApi => "cursor-api",
            Self::OpenAi => "openai",
            Self::Anthropic => "anthropic",
            Self::Gemini => "gemini",
            Self::OpenRouter => "openrouter",
        }
    }
    pub const fn default_executable(&self) -> Option<&'static str> {
        match self {
            Self::ClaudeCode => Some("claude"),
            Self::Codex => Some("codex"),
            Self::Cursor => Some("cursor-agent"),
            Self::CursorAcp => Some("agent"),
            Self::KiroAcp => Some("kiro-cli"),
            Self::OpenCodeAcp => Some("opencode"),
            Self::MuseAcp => Some("muse"),
            Self::PiRpc => Some("pi"),
            Self::Antigravity => Some("agy"),
            _ => None,
        }
    }
    pub const fn is_cli(&self) -> bool {
        matches!(
            self,
            Self::ClaudeCode
                | Self::Codex
                | Self::Cursor
                | Self::CursorAcp
                | Self::KiroAcp
                | Self::OpenCodeAcp
                | Self::MuseAcp
                | Self::PiRpc
                | Self::Antigravity
        )
    }
    pub const fn supports_mcp(&self) -> bool {
        matches!(self, Self::ClaudeCode | Self::Codex)
    }
    pub const fn supports_models(&self) -> bool {
        !self.is_cli()
    }
    pub const fn supports_usage(&self) -> bool {
        matches!(
            self,
            Self::ClaudeCode
                | Self::Codex
                | Self::Antigravity
                | Self::Gemini
                | Self::KiroAcp
                | Self::MuseAcp
        )
    }
    pub const fn supports_transcription(&self) -> bool {
        matches!(self, Self::OpenAi | Self::Gemini | Self::OpenRouter)
    }
    pub const fn default_api_key_env(&self) -> Option<&'static str> {
        match self {
            Self::CursorApi => Some("CURSOR_API_KEY"),
            Self::OpenAi => Some("OPENAI_API_KEY"),
            Self::Anthropic => Some("ANTHROPIC_API_KEY"),
            Self::Gemini => Some("GEMINI_API_KEY"),
            Self::OpenRouter => Some("OPENROUTER_API_KEY"),
            _ => None,
        }
    }
    pub fn pricing_lookup_keys(&self, model: &str) -> Vec<String> {
        if *self == Self::Antigravity {
            vec![format!("gemini/{model}"), model.to_owned()]
        } else {
            vec![model.to_owned()]
        }
    }
}
impl fmt::Display for Vendor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}
impl FromStr for Vendor {
    type Err = String;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::ALL
            .into_iter()
            .find(|vendor| vendor.as_str() == s)
            .ok_or_else(|| format!("unsupported vendor: {s}"))
    }
}
