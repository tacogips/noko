use crate::{
    ApiWire, DecisionEngine, EnvVarName, ExecutionBackend as B, ModelEntry, ModelSource,
    ProviderKind,
};
use std::collections::{BTreeMap, BTreeSet};
/// Built-in model defaults; this table never performs discovery or network access.
/// ACP placeholders select the agent default, not a model ID.
pub fn manifest_models() -> Vec<ModelEntry> {
    let mut models: Vec<ModelEntry> = [
        (B::ClaudeCode, "claude-sonnet"),
        (B::Codex, "codex"),
        (B::CursorAcp, B::CursorAcp.acp_default_model().unwrap()),
        (B::KiroAcp, B::KiroAcp.acp_default_model().unwrap()),
        (B::MuseAcp, B::MuseAcp.acp_default_model().unwrap()),
        (B::OpenCodeAcp, B::OpenCodeAcp.acp_default_model().unwrap()),
        (B::PiRpc, B::PiRpc.acp_default_model().unwrap()),
        (B::Antigravity, "antigravity"),
        (B::OpenAi, "gpt-4o"),
        (B::Anthropic, "claude-sonnet"),
        (B::Gemini, "gemini"),
        (B::OpenRouter, "openrouter"),
        (B::TypeSafe, "typesafe"),
    ]
    .into_iter()
    .map(|(backend, id)| ModelEntry {
        id: id.into(),
        label: id.into(),
        backend,
        reasoning_efforts: Vec::new(),
        options: BTreeMap::new(),
        sources: BTreeSet::from([ModelSource::Manifest]),
    })
    .collect();
    for id in [
        "gemini-4-neon",
        "gemini-4-carbon",
        "gemini-4-argon",
        "gemini-4-hydrogen",
        "gemini-3.8-flash",
        "claude-opus-5-5",
        "claude-sonnet-5-5",
    ] {
        models.push(ModelEntry {
            id: id.into(),
            label: id.into(),
            backend: B::Antigravity,
            reasoning_efforts: ["low", "medium", "high", "xhigh"]
                .map(String::from)
                .to_vec(),
            options: BTreeMap::new(),
            sources: BTreeSet::from([ModelSource::Manifest]),
        });
    }
    for (id, kinds, extractions) in [
        ("perplexity/pplx-decider-v1.3", "Noul,Choice,Score", true),
        (
            "perplexity/pplx-decider-flash-v1.3",
            "Noul,Choice,Score",
            true,
        ),
        (
            "~perplexity/pplx-decider-flash-latest",
            "Noul,Choice,Score",
            true,
        ),
        ("typesafe/jev-1.13", "Noul,Choice,Score,Box", false),
        ("typesafe/jev-1.14", "Noul,Choice,Score,Box", false),
    ] {
        models.push(ModelEntry {
            id: id.into(),
            label: id.into(),
            backend: B::OpenRouter,
            reasoning_efforts: Vec::new(),
            options: BTreeMap::from([
                ("decision_engine".into(), "openrouter".into()),
                ("question_kinds".into(), kinds.into()),
                ("allow_extractions".into(), extractions.to_string()),
            ]),
            sources: BTreeSet::from([ModelSource::Manifest]),
        });
    }
    models
}
pub fn builtin_providers() -> Vec<(B, ProviderKind)> {
    let key = |name: &str| {
        EnvVarName::parse(name).unwrap_or_else(|_| unreachable!("static environment name"))
    };
    vec![
        (
            B::ClaudeCode,
            ProviderKind::CliAgent {
                binary: "claude".into(),
            },
        ),
        (
            B::Codex,
            ProviderKind::CliAgent {
                binary: "codex".into(),
            },
        ),
        (B::CursorAcp, ProviderKind::AcpAgent { launcher: None }),
        (B::KiroAcp, ProviderKind::AcpAgent { launcher: None }),
        (B::MuseAcp, ProviderKind::AcpAgent { launcher: None }),
        (B::OpenCodeAcp, ProviderKind::AcpAgent { launcher: None }),
        (B::PiRpc, ProviderKind::AcpAgent { launcher: None }),
        (
            B::Antigravity,
            ProviderKind::CliAgent {
                binary: "agy".into(),
            },
        ),
        (
            B::OpenAi,
            ProviderKind::ApiKey {
                base_url: "https://api.openai.com/v1".into(),
                api_key_env: key("OPENAI_API_KEY"),
                wire: ApiWire::OpenAiChat,
            },
        ),
        (
            B::Anthropic,
            ProviderKind::ApiKey {
                base_url: "https://api.anthropic.com".into(),
                api_key_env: key("ANTHROPIC_API_KEY"),
                wire: ApiWire::AnthropicMessages,
            },
        ),
        (
            B::Gemini,
            ProviderKind::ApiKey {
                base_url: "https://generativelanguage.googleapis.com".into(),
                api_key_env: key("GEMINI_API_KEY"),
                wire: ApiWire::GeminiGenerate,
            },
        ),
        (
            B::OpenRouter,
            ProviderKind::ApiKey {
                base_url: "https://openrouter.ai/api/v1".into(),
                api_key_env: key("OPENROUTER_API_KEY"),
                wire: ApiWire::OpenRouterChat,
            },
        ),
        (
            B::TypeSafe,
            ProviderKind::DecisionEngine {
                engine: DecisionEngine::TypeSafe,
                question_kinds: vec!["Noul".into(), "Score".into()],
                api_key_env: crate::backend::typesafe_api_key_env(),
            },
        ),
    ]
}
