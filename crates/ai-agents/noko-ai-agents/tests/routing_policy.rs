use noko_ai_agents::{
    core::{ChildEnvironment, EnvMap, McpServer, ToolPolicyPreset, Vendor},
    env::RESERVED_RUNTIME_ENV_VARS,
    policy::{
        CODEX_DISABLED_FEATURES, PolicyError, claude_preset_arguments, codex_preset_arguments,
        resolve_arguments, supports_preset,
    },
    routing::{
        AcpMcpMode, ProviderError, claude_code_environment, claude_mcp_config_args,
        codex_configuration_overrides, codex_mcp_override_args, resolve_implicit_provider,
        validate_mcp_servers, validate_provider,
    },
};
use proptest::prelude::*;
use serde_json::json;
use std::collections::BTreeMap;

proptest! {
    #[test]
    fn reserved_names_are_rejected(i in 0usize..18) {
        prop_assert!(matches!(validate_provider("test", "https://example.com", Some(RESERVED_RUNTIME_ENV_VARS[i])), Err(ProviderError::ReservedApiKeyEnv(_))));
    }
    #[test]
    fn support_matrix_matches_formal(v in 0usize..9, p in any::<bool>()) {
        let vendor = Vendor::ALL[v];
        let preset = if p { ToolPolicyPreset::NoTools } else { ToolPolicyPreset::WebSearch };
        let expected = matches!(vendor, Vendor::ClaudeCode | Vendor::Codex | Vendor::OpenAi | Vendor::Anthropic | Vendor::Gemini) || (vendor == Vendor::CursorApi && p);
        prop_assert_eq!(supports_preset(vendor, preset), expected);
    }
}
#[test]
fn provider_validation_order_and_url_security() {
    assert!(matches!(
        validate_provider("BAD", "bad", Some("!")),
        Err(ProviderError::InvalidName(_))
    ));
    assert!(matches!(
        validate_provider("ok", "bad", Some("!")),
        Err(ProviderError::InvalidBaseUrl(_))
    ));
    assert!(matches!(
        validate_provider("ok", "https://example.com", Some("!")),
        Err(ProviderError::InvalidApiKeyEnv(_))
    ));
    for url in [
        "http://example.com",
        "http://127.0.0.1.evil.com",
        "https://user@example.com",
        "https://@example.com",
        "https://example.com/?x",
        "https://example.com/#x",
    ] {
        assert!(validate_provider("ok", url, None).is_err(), "{url}");
    }
    for url in [
        "https://example.com",
        "http://localhost:80",
        "http://127.0.0.1",
        "http://[::1]:8080",
        "https://例え.テスト",
    ] {
        assert!(validate_provider("ok", url, None).is_ok(), "{url}");
    }
}
#[test]
fn provider_preset_and_secret_handling() {
    let (provider, model) =
        resolve_implicit_provider(Vendor::Codex, None, Some("https://example.com"), None, None)
            .unwrap()
            .unwrap();
    assert_eq!(provider.name, "custom");
    assert_eq!(model.as_deref(), Some("custom"));
    let (provider, _) =
        resolve_implicit_provider(Vendor::ClaudeCode, Some("openrouter"), None, None, None)
            .unwrap()
            .unwrap();
    assert_eq!(provider.base_url.as_str(), "https://openrouter.ai/api");
    assert!(matches!(
        claude_code_environment(&provider, &EnvMap::new()),
        Err(ProviderError::MissingApiKey { .. })
    ));
    let env = EnvMap::from([("OPENROUTER_API_KEY".into(), "secret-value".into())]);
    let child = claude_code_environment(&provider, &env).unwrap();
    assert!(!format!("{child:?}").contains("secret-value"));
    let values: BTreeMap<_, _> = child.iter_exposed().collect();
    assert_eq!(values.get("ANTHROPIC_AUTH_TOKEN"), Some(&"secret-value"));
    assert_eq!(values.get("ANTHROPIC_API_KEY"), Some(&""));
    assert!(!format!("{:?}", codex_configuration_overrides(&provider)).contains("secret-value"));
}
#[test]
fn preset_flags_cover_features_and_switches() {
    for preset in [ToolPolicyPreset::NoTools, ToolPolicyPreset::WebSearch] {
        for reuse in [false, true] {
            for keep in [false, true] {
                let args = codex_preset_arguments(preset, reuse, keep);
                assert_eq!(args.contains(&"--ephemeral".into()), !reuse);
                assert_eq!(
                    args.contains(&"mcp_servers={}".into()),
                    !(keep && preset == ToolPolicyPreset::NoTools)
                );
                for feature in CODEX_DISABLED_FEATURES {
                    assert!(
                        args.windows(2)
                            .any(|pair| pair[0] == "--disable" && pair[1] == feature)
                    );
                }
                let claude = claude_preset_arguments(preset, keep);
                assert_eq!(
                    claude.contains(&"--allowedTools".into()),
                    preset == ToolPolicyPreset::WebSearch
                );
            }
        }
    }
}
fn resolve(
    template: &str,
    trusted: serde_json::Value,
    merged: serde_json::Value,
) -> Result<Vec<String>, PolicyError> {
    let t = BTreeMap::from([("x".to_owned(), trusted)]);
    let m = BTreeMap::from([("x".to_owned(), merged)]);
    resolve_arguments(&[template.to_owned()], &t, &m)
}
#[test]
fn template_fail_closed_precedence_and_literals() {
    assert!(matches!(
        resolve_arguments(&["{{missing}}".into()], &BTreeMap::new(), &BTreeMap::new()),
        Err(PolicyError::TemplateResolutionFailed(_))
    ));
    assert!(matches!(
        resolve("{{x}}", json!(null), json!("shadow")),
        Err(PolicyError::TemplateResolutionFailed(_))
    ));
    assert!(matches!(
        resolve("{{x}}", json!("a"), json!("b")),
        Err(PolicyError::PolicyBlocked(_))
    ));
    for bad in ["a\0b".to_owned(), "x".repeat(65_537)] {
        assert!(matches!(
            resolve("{{x}}", json!(bad), json!(bad)),
            Err(PolicyError::InvalidInput(_))
        ));
    }
    for bad in ["a\nb", "a\rb", "-flag"] {
        assert!(matches!(
            resolve("{{x}}", json!(bad), json!(bad)),
            Err(PolicyError::PolicyBlocked(_))
        ));
    }
    assert_eq!(
        resolve("-flag", json!(null), json!(null)).unwrap(),
        ["-flag"]
    );
    assert_eq!(
        resolve_arguments(
            &["{{x.y}}".into()],
            &BTreeMap::from([("x".into(), json!({"y":"safe"}))]),
            &BTreeMap::from([("x".into(), json!({"y":"safe"}))])
        )
        .unwrap(),
        ["safe"]
    );
}
fn server(name: &str, command: &str) -> McpServer {
    McpServer {
        name: name.into(),
        server_type: Some("stdio".into()),
        command: command.into(),
        args: vec!["a\"b".into()],
        env: ChildEnvironment::new(),
    }
}
#[test]
fn mcp_validation_and_rendering() {
    let rel = server("a", "cmd");
    assert!(
        validate_mcp_servers(AcpMcpMode::V1, Vendor::Cursor, std::slice::from_ref(&rel))
            .unwrap()
            .is_empty()
    );
    assert!(
        validate_mcp_servers(AcpMcpMode::V2, Vendor::Cursor, std::slice::from_ref(&rel)).is_err()
    );
    assert!(
        validate_mcp_servers(AcpMcpMode::V2, Vendor::Codex, std::slice::from_ref(&rel)).is_err()
    );
    let valid = server("a", "/bin/echo");
    assert!(
        validate_mcp_servers(
            AcpMcpMode::V2,
            Vendor::Codex,
            &[valid.clone(), valid.clone()]
        )
        .is_err()
    );
    let mut absent_type = valid.clone();
    absent_type.server_type = None;
    assert!(
        validate_mcp_servers(
            AcpMcpMode::V1,
            Vendor::Codex,
            std::slice::from_ref(&absent_type)
        )
        .is_ok()
    );
    assert!(validate_mcp_servers(AcpMcpMode::V2, Vendor::Codex, &[absent_type]).is_err());
    let mut non_stdio = valid.clone();
    non_stdio.server_type = Some("http".into());
    assert!(validate_mcp_servers(AcpMcpMode::V2, Vendor::Codex, &[non_stdio]).is_err());
    assert!(
        validate_mcp_servers(AcpMcpMode::V2, Vendor::Codex, std::slice::from_ref(&valid)).is_ok()
    );
    let json_args = claude_mcp_config_args(std::slice::from_ref(&valid)).unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&json_args[1]).unwrap()["mcpServers"]["a"]["args"]
            [0],
        "a\"b"
    );
    assert!(
        codex_mcp_override_args(&[valid])
            .iter()
            .any(|s| s.contains("a\\\"b"))
    );
}
