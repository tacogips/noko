use noko_modelcatalog::{
    CustomModel, EnvVarName, ExecutionBackend, ProviderId, ProviderInstance, ProviderKind,
};
use std::collections::BTreeMap;

fn instance(id: &str) -> ProviderInstance {
    ProviderInstance {
        label: None,
        id: ProviderId::parse(id).unwrap(),
        driver: ExecutionBackend::Codex,
        kind: ProviderKind::CliAgent {
            binary: "codex".into(),
        },
        env: vec![],
        custom_models: vec![],
    }
}

#[test]
fn rejects_reserved_backend_id() {
    assert_eq!(
        ProviderId::parse("codex").unwrap_err().to_string(),
        "provider_instance_reserved"
    );
}

#[test]
fn rejects_bad_provider_id() {
    for value in ["", "A", "-bad", "bad space", &"a".repeat(65)] {
        assert!(ProviderId::parse(value).is_err(), "{value}");
    }
    assert!(ProviderId::parse("my/provider_1-test").is_ok());
}

#[test]
fn rejects_bad_env_name() {
    for value in ["", "1KEY", "lower", "HAS-DASH"] {
        assert!(EnvVarName::parse(value).is_err(), "{value}");
    }
    assert!(EnvVarName::parse("_API_KEY2").is_ok());
}

#[test]
fn rejects_custom_model_default() {
    let mut provider = instance("my-codex");
    provider.custom_models.push(CustomModel {
        id: "default".into(),
        label: "Default".into(),
        options: BTreeMap::new(),
    });
    assert_eq!(
        provider.validate().unwrap_err().to_string(),
        "custom_model_default"
    );
}

#[test]
fn rejects_duplicate_custom_model_ids() {
    let mut provider = instance("my-codex");
    let model = CustomModel {
        id: "example".into(),
        label: "Example".into(),
        options: BTreeMap::new(),
    };
    provider.custom_models.push(model.clone());
    assert!(provider.validate().is_ok());
    provider.custom_models.push(model);
    assert_eq!(
        provider.validate().unwrap_err().to_string(),
        "custom_model_duplicate"
    );
}

#[test]
fn no_opencode_backend() {
    assert!(serde_json::from_str::<ExecutionBackend>("\"opencode\"").is_err());
}

#[test]
fn cursor_only_via_acp() {
    assert!(serde_json::from_str::<ExecutionBackend>("\"cursor\"").is_err());
    assert!(serde_json::from_str::<ExecutionBackend>("\"cursor-api\"").is_err());
    assert_eq!(ExecutionBackend::CursorAcp.id(), "cursor-acp");
    let builtins = noko_modelcatalog::builtin_providers();
    for (driver, kind) in &builtins {
        let mut provider = instance("test-provider");
        provider.driver = *driver;
        provider.kind = kind.clone();
        assert!(provider.validate().is_ok(), "{driver:?}");
        for (other_driver, other_kind) in &builtins {
            if driver != other_driver {
                provider.kind = other_kind.clone();
                let same_cli = matches!(
                    driver,
                    ExecutionBackend::ClaudeCode
                        | ExecutionBackend::Codex
                        | ExecutionBackend::Antigravity
                ) && matches!(
                    other_driver,
                    ExecutionBackend::ClaudeCode
                        | ExecutionBackend::Codex
                        | ExecutionBackend::Antigravity
                );
                let same_acp = matches!(
                    driver,
                    ExecutionBackend::CursorAcp
                        | ExecutionBackend::KiroAcp
                        | ExecutionBackend::MuseAcp
                        | ExecutionBackend::OpenCodeAcp
                        | ExecutionBackend::PiRpc
                ) && matches!(
                    other_driver,
                    ExecutionBackend::CursorAcp
                        | ExecutionBackend::KiroAcp
                        | ExecutionBackend::MuseAcp
                        | ExecutionBackend::OpenCodeAcp
                        | ExecutionBackend::PiRpc
                );
                if !same_cli && !same_acp {
                    assert_eq!(
                        provider.validate().unwrap_err().to_string(),
                        "provider_kind_mismatch",
                        "{driver:?} vs {other_driver:?}"
                    );
                }
            }
        }
    }
}

#[test]
fn kiro_catalog_default_and_provider() {
    assert_eq!(ExecutionBackend::KiroAcp.id(), "kiro-acp");
    assert_eq!(ExecutionBackend::KiroAcp.acp_default_model(), Some("kiro"));
    assert!(ProviderId::parse("kiro-acp").is_err());
    assert!(
        noko_modelcatalog::manifest_models()
            .iter()
            .any(|m| m.backend == ExecutionBackend::KiroAcp && m.id == "kiro")
    );
    assert!(
        noko_modelcatalog::builtin_providers()
            .iter()
            .any(|(b, kind)| *b == ExecutionBackend::KiroAcp
                && matches!(kind, ProviderKind::AcpAgent { launcher: None }))
    );
}

#[test]
fn muse_catalog_default_and_provider() {
    assert_eq!(ExecutionBackend::ALL.len(), 13);
    assert_eq!(ExecutionBackend::MuseAcp.id(), "muse-acp");
    assert_eq!(
        serde_json::to_string(&ExecutionBackend::MuseAcp).unwrap(),
        "\"muse-acp\""
    );
    assert_eq!(
        serde_json::from_str::<ExecutionBackend>("\"muse-acp\"").unwrap(),
        ExecutionBackend::MuseAcp
    );
    assert_eq!(ExecutionBackend::MuseAcp.acp_default_model(), Some("muse"));
    assert_eq!(
        ProviderId::parse("muse-acp").unwrap_err().to_string(),
        "provider_instance_reserved"
    );
    assert!(
        noko_modelcatalog::manifest_models()
            .iter()
            .any(|m| m.backend == ExecutionBackend::MuseAcp && m.id == "muse")
    );
    assert!(
        noko_modelcatalog::builtin_providers()
            .iter()
            .any(|(b, kind)| *b == ExecutionBackend::MuseAcp
                && matches!(kind, ProviderKind::AcpAgent { launcher: None }))
    );
}

#[test]
fn openrouter_decisions_driver_defaults_and_models() {
    use noko_modelcatalog::DecisionEngine;
    let kind: ProviderKind = serde_json::from_value(serde_json::json!({
        "DecisionEngine": { "engine": "OpenRouterDecisions", "question_kinds": ["Noul", "Choice", "Score"] }
    })).unwrap();
    assert!(
        matches!(&kind, ProviderKind::DecisionEngine { engine: DecisionEngine::OpenRouterDecisions, api_key_env, .. } if api_key_env.as_str() == "OPENROUTER_API_KEY")
    );
    let mut provider = instance("decision-provider");
    provider.driver = ExecutionBackend::OpenRouter;
    provider.kind = kind;
    assert!(provider.validate().is_ok());
    for driver in ExecutionBackend::ALL {
        if driver != ExecutionBackend::OpenRouter {
            provider.driver = driver;
            assert_eq!(
                provider.validate().unwrap_err().to_string(),
                "provider_kind_mismatch"
            );
        }
    }
    let models = noko_modelcatalog::manifest_models();
    for (id, kinds, extractions) in [
        ("perplexity/pplx-decider-v1.3", "Noul,Choice,Score", "true"),
        (
            "perplexity/pplx-decider-flash-v1.3",
            "Noul,Choice,Score",
            "true",
        ),
        (
            "~perplexity/pplx-decider-flash-latest",
            "Noul,Choice,Score",
            "true",
        ),
        ("typesafe/jev-1.13", "Noul,Choice,Score,Box", "false"),
        ("typesafe/jev-1.14", "Noul,Choice,Score,Box", "false"),
    ] {
        let model = models
            .iter()
            .find(|model| model.backend == ExecutionBackend::OpenRouter && model.id == id)
            .unwrap();
        assert_eq!(
            model.options.get("decision_engine").map(String::as_str),
            Some("openrouter")
        );
        assert_eq!(
            model.options.get("question_kinds").map(String::as_str),
            Some(kinds)
        );
        assert_eq!(
            model.options.get("allow_extractions").map(String::as_str),
            Some(extractions)
        );
    }
}

#[test]
fn opencode_catalog_default_and_provider() {
    assert_eq!(ExecutionBackend::OpenCodeAcp.id(), "opencode-acp");
    assert_eq!(
        serde_json::to_string(&ExecutionBackend::OpenCodeAcp).unwrap(),
        "\"opencode-acp\""
    );
    assert_eq!(
        ExecutionBackend::OpenCodeAcp.acp_default_model(),
        Some("opencode")
    );
    assert!(ProviderId::parse("opencode-acp").is_err());
    assert!(
        noko_modelcatalog::manifest_models()
            .iter()
            .any(|m| m.backend == ExecutionBackend::OpenCodeAcp && m.id == "opencode")
    );
    assert!(
        noko_modelcatalog::builtin_providers()
            .iter()
            .any(|(b, kind)| *b == ExecutionBackend::OpenCodeAcp
                && matches!(kind, ProviderKind::AcpAgent { launcher: None }))
    );
}

#[test]
fn legacy_provider_without_label_deserializes() {
    let original = instance("legacy");
    let mut value = serde_json::to_value(&original).unwrap();
    value.as_object_mut().unwrap().remove("label");
    let restored: ProviderInstance = serde_json::from_value(value).unwrap();
    assert_eq!(restored.label, None);
    assert_eq!(restored.custom_models, original.custom_models);
}
