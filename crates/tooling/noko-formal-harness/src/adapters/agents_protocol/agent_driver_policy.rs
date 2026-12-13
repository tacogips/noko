use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_ai_agents::{
    core::{
        PermissionDecision, PermissionOption, PermissionOptionKind, PermissionPolicy,
        ToolPolicyPreset, Vendor, select_permission_option,
    },
    env::RESERVED_RUNTIME_ENV_VARS,
    policy::supports_preset,
    routing::validate_provider,
    utilities::transcription::{TranscriptionFailureKind, classify_transcription_failure},
};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "dispatch",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-ai-agents",
            item: "noko_ai_agents::driver::dispatch::MultiVendorExecutor::open_session",
            why: "noko_ai_agents::driver::dispatch::MultiVendorExecutor::open_session matches the vendor to a configured trait-object driver and delegates session opening. A pure vendor decision requires separating selection from driver availability and async opening.",
        }),
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "isCLI",
        kind: AdapterKind::Direct { call: is_cli },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "supportsMCP",
        kind: AdapterKind::Direct { call: supports_mcp },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "supportsModels",
        kind: AdapterKind::Direct {
            call: supports_models,
        },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "supportsUsage",
        kind: AdapterKind::Direct {
            call: supports_usage,
        },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "supportsTranscription",
        kind: AdapterKind::Direct {
            call: supports_transcription,
        },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "classifyReadiness",
        kind: AdapterKind::Direct { call: readiness },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "parseCliClientFlags",
        kind: AdapterKind::Direct {
            call: parse_cli_client_flags,
        },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "classifyTranscriptionFailure",
        kind: AdapterKind::Direct {
            call: transcription,
        },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "cursorLaunch",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-ai-agents",
            item: "noko_ai_agents::driver::acp_external::ConfinedAcpExecutor::open_session",
            why: "noko_ai_agents::driver::acp_external::ConfinedAcpExecutor::open_session binds validation to grants and child-process I/O; a model transition requires extracting those effects.",
        }),
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "matchesPolicy",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "selectPermissionOption",
        }),
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "selectPermissionOption",
        kind: AdapterKind::Direct { call: permission },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "checkTemplate",
        kind: AdapterKind::Direct { call: template },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "openSessionWithEnv",
        kind: AdapterKind::Direct {
            call: open_session_with_env,
        },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "supportsPreset",
        kind: AdapterKind::Direct { call: preset },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "validateProvider",
        kind: AdapterKind::Direct { call: provider },
    },
    AdapterEntry {
        module: "Agents.AgentDriverPolicy",
        function: "reservedRuntimeEnvVars",
        kind: AdapterKind::Direct { call: reserved },
    },
];
fn keys(v: &Value, names: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, names)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn variant(v: &Value) -> Result<&str, AdapterError> {
    keys(v, &["kind", "fields"])?;
    keys(&v["fields"], &[])?;
    v["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("kind".into()))
}
fn vendor(v: &Value) -> Result<Vendor, AdapterError> {
    Ok(match variant(v)? {
        "claudeCode" => Vendor::ClaudeCode,
        "codex" => Vendor::Codex,
        "cursor" => Vendor::Cursor,
        "cursorAcp" => Vendor::CursorAcp,
        "kiroAcp" => Vendor::KiroAcp,
        "openCodeAcp" => Vendor::OpenCodeAcp,
        "museAcp" => Vendor::MuseAcp,
        "piRpc" => Vendor::PiRpc,
        "antigravity" => Vendor::Antigravity,
        "cursorApi" => Vendor::CursorApi,
        "openai" => Vendor::OpenAi,
        "anthropic" => Vendor::Anthropic,
        "gemini" => Vendor::Gemini,
        "openrouter" => Vendor::OpenRouter,
        _ => return Err(AdapterError::Decode("vendor".into())),
    })
}
fn capability(a: &Value, key: &str, f: fn(&Vendor) -> bool) -> Result<Value, AdapterError> {
    keys(a, &[key])?;
    Ok(json!(f(&vendor(&a[key])?)))
}
fn is_cli(a: &Value) -> Result<Value, AdapterError> {
    capability(a, "x", Vendor::is_cli)
}
fn supports_mcp(a: &Value) -> Result<Value, AdapterError> {
    capability(a, "x", Vendor::supports_mcp)
}
fn supports_models(a: &Value) -> Result<Value, AdapterError> {
    capability(a, "v", Vendor::supports_models)
}
fn supports_usage(a: &Value) -> Result<Value, AdapterError> {
    capability(a, "x", Vendor::supports_usage)
}
fn supports_transcription(a: &Value) -> Result<Value, AdapterError> {
    capability(a, "x", Vendor::supports_transcription)
}
fn preset(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["x", "x_1"])?;
    let p = match variant(&a["x_1"])? {
        "noTools" => ToolPolicyPreset::NoTools,
        "webSearch" => ToolPolicyPreset::WebSearch,
        _ => return Err(AdapterError::Decode("preset".into())),
    };
    Ok(json!(supports_preset(vendor(&a["x"])?, p)))
}
fn reserved(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &[])?;
    Ok(json!(RESERVED_RUNTIME_ENV_VARS))
}
fn provider(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["apiKeyEnv"])?;
    let key = a["apiKeyEnv"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("apiKeyEnv".into()))?;
    if key.is_empty()
        || !key
            .bytes()
            .enumerate()
            .all(|(i, c)| c.is_ascii_alphabetic() || c == b'_' || (i > 0 && c.is_ascii_digit()))
    {
        return Err(AdapterError::Domain(
            "environment name must be valid".into(),
        ));
    }
    Ok(json!(
        validate_provider("example", "https://example.com", Some(key)).is_ok()
    ))
}
fn transcription(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["i"])?;
    let i = &a["i"];
    keys(
        i,
        &[
            "transportError",
            "vendorQuota",
            "vendorRateLimit",
            "httpStatus",
        ],
    )?;
    let b = |k: &str| i[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()));
    let n = crate::canon::decode_u64(&i["httpStatus"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let status = u16::try_from(n).map_err(|_| AdapterError::Domain("status exceeds u16".into()))?;
    let k = match classify_transcription_failure(
        b("transportError")?,
        b("vendorQuota")?,
        b("vendorRateLimit")?,
        status,
    ) {
        TranscriptionFailureKind::Transport => "transport",
        TranscriptionFailureKind::QuotaExhausted => "quotaExhausted",
        TranscriptionFailureKind::RateLimited => "rateLimited",
        TranscriptionFailureKind::ServerError => "serverError",
        TranscriptionFailureKind::AuthFailed => "authFailed",
        TranscriptionFailureKind::InvalidRequest => "invalidRequest",
        TranscriptionFailureKind::Unknown => "unknown",
    };
    Ok(json!({"kind":k,"fields":{}}))
}
fn permission(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["policy", "offered"])?;
    let p = match variant(&a["policy"])? {
        "allow" => PermissionPolicy::Allow,
        "reject" => PermissionPolicy::Reject,
        "cancel" => PermissionPolicy::Cancel,
        _ => return Err(AdapterError::Decode("policy".into())),
    };
    let options = a["offered"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("offered".into()))?
        .iter()
        .map(|v| {
            keys(v, &["id", "kind"])?;
            let id = v["id"]
                .as_str()
                .ok_or_else(|| AdapterError::Decode("id".into()))?
                .to_owned();
            let k = &v["kind"];
            keys(k, &["kind", "fields"])?;
            let kind = match k["kind"].as_str() {
                Some("other") => {
                    keys(&k["fields"], &["s"])?;
                    PermissionOptionKind::Other(
                        k["fields"]["s"]
                            .as_str()
                            .ok_or_else(|| AdapterError::Decode("s".into()))?
                            .into(),
                    )
                }
                Some(x) => {
                    keys(&k["fields"], &[])?;
                    match x {
                        "allowOnce" => PermissionOptionKind::AllowOnce,
                        "allowAlways" => PermissionOptionKind::AllowAlways,
                        "rejectOnce" => PermissionOptionKind::RejectOnce,
                        "rejectAlways" => PermissionOptionKind::RejectAlways,
                        _ => return Err(AdapterError::Decode("kind".into())),
                    }
                }
                None => return Err(AdapterError::Decode("kind".into())),
            };
            Ok(PermissionOption {
                id,
                kind,
                name: String::new(),
            })
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    Ok(match select_permission_option(p, &options) {
        PermissionDecision::Cancelled => json!({"kind":"cancelled","fields":{}}),
        PermissionDecision::Selected(id) => json!({"kind":"selected","fields":{"id":id}}),
    })
}

fn readiness(a: &Value) -> Result<Value, AdapterError> {
    use noko_ai_agents::executor::{
        DefaultReadinessChecker, ReadinessChecker, ReadinessDetail, ReadinessParams,
        ReadinessStatus,
    };
    keys(a, &["f"])?;
    let f = &a["f"];
    keys(f, &["vendor", "versionSupported", "available"])?;
    let vendor = vendor(&f["vendor"])?;
    let supported = f["versionSupported"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("versionSupported".into()))?;
    let available = f["available"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("available".into()))?;
    let mut env: noko_ai_agents::core::EnvMap = Default::default();
    if available {
        env.insert("FIXTURE_KEY".into(), "fixture".into());
    }
    let params = ReadinessParams {
        vendor,
        protocol_version: if supported { "1.0" } else { "invalid" }.into(),
        executable: Some(
            if available {
                "/bin/sh"
            } else {
                "noko-formal-missing-executable"
            }
            .into(),
        ),
        api_key_env: Some("FIXTURE_KEY".into()),
        env,
    };
    let result = DefaultReadinessChecker.readiness(&params);
    Ok(match result {
        ReadinessStatus::Ready => json!({"kind":"ready","fields":{}}),
        ReadinessStatus::Unavailable(d) => {
            let k = match d {
                ReadinessDetail::UnsupportedVersion => "unsupportedVersion",
                ReadinessDetail::MissingExecutable => "missingExecutable",
                ReadinessDetail::MissingCredential => "missingCredential",
            };
            json!({"kind":"unavailable","fields":{"detail":{"kind":k,"fields":{}}}})
        }
    })
}
fn template(a: &Value) -> Result<Value, AdapterError> {
    use noko_ai_agents::policy::{PolicyError, TemplateValues, resolve_arguments};
    keys(a, &["i"])?;
    let i = &a["i"];
    keys(
        i,
        &[
            "hasTemplateRef",
            "trustedBinding",
            "shadowedByUpstream",
            "hasNulOrOversize",
            "injectsNewline",
            "startsWithTemplateAndDash",
        ],
    )?;
    let b = |k: &str| i[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()));
    let has = b("hasTemplateRef")?;
    let shadow = b("shadowedByUpstream")?;
    let bad = b("hasNulOrOversize")?;
    let newline = b("injectsNewline")?;
    let dash = b("startsWithTemplateAndDash")?;
    let binding = &i["trustedBinding"];
    keys(binding, &["kind", "fields"])?;
    let mut trusted = TemplateValues::new();
    match binding["kind"].as_str() {
        Some("missing") => keys(&binding["fields"], &[])?,
        Some("nullVal") => {
            keys(&binding["fields"], &[])?;
            trusted.insert("x".into(), Value::Null);
        }
        Some("present") => {
            keys(&binding["fields"], &["val"])?;
            let text = binding["fields"]["val"]
                .as_str()
                .ok_or_else(|| AdapterError::Decode("val".into()))?;
            if bad != (text.contains('\0') || text.len() > 65536)
                || newline != text.contains(['\n', '\r'])
                || dash != text.starts_with('-')
            {
                return Err(AdapterError::Domain(
                    "template flags must describe binding".into(),
                ));
            }
            trusted.insert("x".into(), json!(text));
        }
        _ => return Err(AdapterError::Decode("binding".into())),
    }
    if !has && (shadow || newline || dash) {
        return Err(AdapterError::Domain("unused template facts".into()));
    }
    let mut merged = trusted.clone();
    if shadow {
        merged.insert("x".into(), json!("different"));
    }
    let text = if has {
        "{{x}}".to_owned()
    } else if bad {
        "\0".to_owned()
    } else {
        "literal".to_owned()
    };
    let kind = match resolve_arguments(&[text], &trusted, &merged) {
        Ok(_) => "ok",
        Err(PolicyError::TemplateResolutionFailed(_)) => "templateResolutionFailed",
        Err(PolicyError::PolicyBlocked(_)) => "policyBlocked",
        Err(PolicyError::InvalidInput(_)) => "invalidInput",
        Err(_) => return Err(AdapterError::Rust("unexpected policy error".into())),
    };
    Ok(json!({"kind":kind,"fields":{}}))
}

fn open_session_with_env(a: &Value) -> Result<Value, AdapterError> {
    use noko_ai_agents::{
        core::{AgentError, EnvMap},
        inproc::HostOptions,
    };
    keys(a, &["x"])?;
    let x = &a["x"];
    keys(x, &["kind", "fields"])?;
    let env = match x["kind"].as_str() {
        Some("missing") => {
            keys(&x["fields"], &[])?;
            None
        }
        Some("provided") => {
            keys(&x["fields"], &["vars"])?;
            let pairs: Vec<(String, String)> = serde_json::from_value(x["fields"]["vars"].clone())
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            Some(pairs.into_iter().collect::<EnvMap>())
        }
        _ => return Err(AdapterError::Decode("environment supply".into())),
    };
    let kind = match HostOptions::try_with_optional_env(env) {
        Ok(_) => "ok",
        Err(AgentError::EnvNotProvided) => "envNotProvided",
        Err(_) => return Err(AdapterError::Rust("unexpected environment error".into())),
    };
    Ok(json!({"kind":kind,"fields":{}}))
}

fn parse_cli_client_flags(args: &Value) -> Result<Value, AdapterError> {
    let f = &args["f"];
    let boolean = |key: &str| {
        f[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let agent = boolean("hasAgent")?;
    let permissions = boolean("hasPermissions")?;
    let policy = boolean("hasPermissionPolicy")?;
    let before = boolean("permissionsBeforeAgent")?;
    let mut options = Vec::new();
    if before && permissions {
        options.extend(["--permissions".to_owned(), "ask".to_owned()]);
    }
    if agent {
        options.extend(["--agent".to_owned(), "example".to_owned()]);
    }
    if !before && permissions {
        options.extend(["--permissions".to_owned(), "ask".to_owned()]);
    }
    if policy {
        options.extend(["--permission".to_owned(), "allow".to_owned()]);
    }
    let result = noko_ai_agents::formal_hooks::parse_client_flags(&options);
    Ok(json!({"kind":if result.is_ok() { "ok" } else { "usageError" }, "fields":{}}))
}
