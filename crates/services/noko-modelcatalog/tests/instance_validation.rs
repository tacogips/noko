use noko_modelcatalog::{
    CustomModel, EnvVarName, ExecutionBackend, ProviderId, ProviderInstance, ProviderKind,
};
use std::collections::BTreeMap;

fn instance(id: &str) -> ProviderInstance {
    ProviderInstance {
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
                    ExecutionBackend::CursorAcp | ExecutionBackend::KiroAcp
                ) && matches!(
                    other_driver,
                    ExecutionBackend::CursorAcp | ExecutionBackend::KiroAcp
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
