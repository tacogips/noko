//! Trusted agent backend selection.

use noko_ai_agents::core::Vendor;
use std::str::FromStr;

/// The supported agent backends selected by the trusted host.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AgentBackend {
    Codex,
    ClaudeCode,
    CursorCli,
    CursorAcp,
    KiroAcp,
    MuseAcp,
    OpenCodeAcp,
    PiRpc,
    Antigravity,
    OpenAi,
    Anthropic,
    Gemini,
    CursorSdk,
}

impl AgentBackend {
    /// Maps a trusted backend to its executor vendor.
    #[must_use]
    pub const fn vendor(self) -> Vendor {
        match self {
            Self::Codex => Vendor::Codex,
            Self::ClaudeCode => Vendor::ClaudeCode,
            Self::CursorCli => Vendor::Cursor,
            Self::CursorAcp => Vendor::CursorAcp,
            Self::KiroAcp => Vendor::KiroAcp,
            Self::MuseAcp => Vendor::MuseAcp,
            Self::OpenCodeAcp => Vendor::OpenCodeAcp,
            Self::PiRpc => Vendor::PiRpc,
            Self::Antigravity => Vendor::Antigravity,
            Self::OpenAi => Vendor::OpenAi,
            Self::Anthropic => Vendor::Anthropic,
            Self::Gemini => Vendor::Gemini,
            Self::CursorSdk => Vendor::CursorApi,
        }
    }
}

impl AgentBackend {
    /// Whether a conversation of one turn can be continued by a later one.
    #[must_use]
    pub const fn resumes_vendor_session(self) -> bool {
        !matches!(self, Self::OpenCodeAcp | Self::PiRpc)
    }

    /// The backend as named in diagnostics.
    #[must_use]
    pub const fn label(self) -> &'static str {
        match self {
            Self::Codex => "Codex",
            Self::ClaudeCode => "Claude Code",
            Self::CursorCli | Self::CursorAcp => "Cursor",
            Self::KiroAcp => "Kiro ACP",
            Self::MuseAcp => "Muse ACP",
            Self::OpenCodeAcp => "OpenCode ACP",
            Self::PiRpc => "Pi RPC",
            Self::Antigravity => "Antigravity",
            Self::OpenAi => "OpenAI",
            Self::Anthropic => "Anthropic",
            Self::Gemini => "Gemini",
            Self::CursorSdk => "Cursor SDK",
        }
    }
}

impl FromStr for AgentBackend {
    type Err = &'static str;

    fn from_str(name: &str) -> Result<Self, Self::Err> {
        match name {
            "codexAgent" => Ok(Self::Codex),
            "claudeCodeAgent" => Ok(Self::ClaudeCode),
            "cursorCliAgent" => Ok(Self::CursorCli),
            "cursorAcpAgent" => Ok(Self::CursorAcp),
            "kiroAcpAgent" => Ok(Self::KiroAcp),
            "museAcpAgent" => Ok(Self::MuseAcp),
            "opencodeAcpAgent" => Ok(Self::OpenCodeAcp),
            "piRpcAgent" => Ok(Self::PiRpc),
            "antigravityAgent" => Ok(Self::Antigravity),
            "officialOpenAISDK" => Ok(Self::OpenAi),
            "officialAnthropicSDK" => Ok(Self::Anthropic),
            "officialGeminiSDK" => Ok(Self::Gemini),
            "officialCursorSDK" => Ok(Self::CursorSdk),
            _ => Err("unsupported agent backend"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selects_only_supported_agent_backends() {
        for (name, vendor) in [
            ("codexAgent", Vendor::Codex),
            ("claudeCodeAgent", Vendor::ClaudeCode),
            ("cursorCliAgent", Vendor::Cursor),
            ("cursorAcpAgent", Vendor::CursorAcp),
            ("kiroAcpAgent", Vendor::KiroAcp),
            ("museAcpAgent", Vendor::MuseAcp),
            ("opencodeAcpAgent", Vendor::OpenCodeAcp),
            ("piRpcAgent", Vendor::PiRpc),
            ("antigravityAgent", Vendor::Antigravity),
            ("officialOpenAISDK", Vendor::OpenAi),
            ("officialAnthropicSDK", Vendor::Anthropic),
            ("officialGeminiSDK", Vendor::Gemini),
            ("officialCursorSDK", Vendor::CursorApi),
        ] {
            assert_eq!(name.parse::<AgentBackend>().unwrap().vendor(), vendor);
        }
        let muse = "museAcpAgent".parse::<AgentBackend>().unwrap();
        assert_eq!(muse.label(), "Muse ACP");
        assert!(muse.resumes_vendor_session());
        for name in [
            "openCodeAgent",
            "codex",
            "openrouter",
            "antigravity",
            "",
            "CodexAgent",
        ] {
            assert!(name.parse::<AgentBackend>().is_err());
        }
    }
}
