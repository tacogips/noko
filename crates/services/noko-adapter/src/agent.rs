//! Trusted agent backend selection.

use noko_ai_agents::core::Vendor;
use std::str::FromStr;

/// The supported agent backends selected by the trusted host.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AgentBackend {
    Codex,
    ClaudeCode,
    CursorCli,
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
            Self::OpenAi => Vendor::OpenAi,
            Self::Anthropic => Vendor::Anthropic,
            Self::Gemini => Vendor::Gemini,
            Self::CursorSdk => Vendor::CursorApi,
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
    fn selects_only_the_seven_planned_backends() {
        for (name, vendor) in [
            ("codexAgent", Vendor::Codex),
            ("claudeCodeAgent", Vendor::ClaudeCode),
            ("cursorCliAgent", Vendor::Cursor),
            ("officialOpenAISDK", Vendor::OpenAi),
            ("officialAnthropicSDK", Vendor::Anthropic),
            ("officialGeminiSDK", Vendor::Gemini),
            ("officialCursorSDK", Vendor::CursorApi),
        ] {
            assert_eq!(name.parse::<AgentBackend>().unwrap().vendor(), vendor);
        }
        for name in ["codex", "openrouter", "antigravity", "", "CodexAgent"] {
            assert!(name.parse::<AgentBackend>().is_err());
        }
    }
}
