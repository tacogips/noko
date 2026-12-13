use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ExecutionBackend {
    ClaudeCode,
    Codex,
    CursorAcp,
    KiroAcp,
    MuseAcp,
    #[serde(rename = "opencode-acp")]
    OpenCodeAcp,
    PiRpc,
    Antigravity,
    OpenAi,
    Anthropic,
    Gemini,
    OpenRouter,
    TypeSafe,
}
impl ExecutionBackend {
    pub const ALL: [Self; 13] = [
        Self::ClaudeCode,
        Self::Codex,
        Self::CursorAcp,
        Self::KiroAcp,
        Self::MuseAcp,
        Self::OpenCodeAcp,
        Self::PiRpc,
        Self::Antigravity,
        Self::OpenAi,
        Self::Anthropic,
        Self::Gemini,
        Self::OpenRouter,
        Self::TypeSafe,
    ];
    /// ACP catalog placeholder denoting the agent's default model.
    pub const fn acp_default_model(self) -> Option<&'static str> {
        match self {
            Self::CursorAcp => Some("cursor"),
            Self::KiroAcp => Some("kiro"),
            Self::MuseAcp => Some("muse"),
            Self::OpenCodeAcp => Some("opencode"),
            Self::PiRpc => Some("pi"),
            _ => None,
        }
    }
    pub const fn id(self) -> &'static str {
        match self {
            Self::ClaudeCode => "claude-code",
            Self::Codex => "codex",
            Self::CursorAcp => "cursor-acp",
            Self::KiroAcp => "kiro-acp",
            Self::MuseAcp => "muse-acp",
            Self::OpenCodeAcp => "opencode-acp",
            Self::PiRpc => "pi-rpc",
            Self::Antigravity => "antigravity",
            Self::OpenAi => "openai",
            Self::Anthropic => "anthropic",
            Self::Gemini => "gemini",
            Self::OpenRouter => "openrouter",
            Self::TypeSafe => "typesafe",
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ApiWire {
    OpenAiChat,
    AnthropicMessages,
    GeminiGenerate,
    OpenRouterChat,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum DecisionEngine {
    TypeSafe,
    OpenRouterDecisions,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(from = "ProviderKindInput")]
pub enum ProviderKind {
    CliAgent {
        binary: String,
    },
    AcpAgent {
        launcher: Option<std::path::PathBuf>,
    },
    ApiKey {
        base_url: String,
        api_key_env: crate::EnvVarName,
        wire: ApiWire,
    },
    DecisionEngine {
        engine: DecisionEngine,
        question_kinds: Vec<String>,
        api_key_env: crate::EnvVarName,
    },
}

pub(crate) fn typesafe_api_key_env() -> crate::EnvVarName {
    crate::EnvVarName::parse("TYPESAFE_API_KEY")
        .unwrap_or_else(|_| unreachable!("static environment name"))
}

#[derive(Deserialize)]
enum ProviderKindInput {
    CliAgent {
        binary: String,
    },
    AcpAgent {
        launcher: Option<std::path::PathBuf>,
    },
    ApiKey {
        base_url: String,
        api_key_env: crate::EnvVarName,
        wire: ApiWire,
    },
    DecisionEngine {
        engine: DecisionEngine,
        question_kinds: Vec<String>,
        #[serde(default)]
        api_key_env: Option<crate::EnvVarName>,
    },
}

impl From<ProviderKindInput> for ProviderKind {
    fn from(value: ProviderKindInput) -> Self {
        match value {
            ProviderKindInput::CliAgent { binary } => Self::CliAgent { binary },
            ProviderKindInput::AcpAgent { launcher } => Self::AcpAgent { launcher },
            ProviderKindInput::ApiKey {
                base_url,
                api_key_env,
                wire,
            } => Self::ApiKey {
                base_url,
                api_key_env,
                wire,
            },
            ProviderKindInput::DecisionEngine {
                engine,
                question_kinds,
                api_key_env,
            } => Self::DecisionEngine {
                engine,
                question_kinds,
                api_key_env: api_key_env.unwrap_or_else(|| match engine {
                    DecisionEngine::TypeSafe => typesafe_api_key_env(),
                    DecisionEngine::OpenRouterDecisions => {
                        crate::EnvVarName::parse("OPENROUTER_API_KEY")
                            .unwrap_or_else(|_| unreachable!("static environment name"))
                    }
                }),
            },
        }
    }
}
