use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "validOperationName",
        kind: AdapterKind::Direct {
            call: operation_name,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "pollingOutcome",
        kind: AdapterKind::Direct {
            call: polling_outcome,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "requestSummary",
        kind: AdapterKind::Direct {
            call: request_summary,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "iamProjectValid",
        kind: AdapterKind::Direct { call: iam_project },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "inlineFlagValid",
        kind: AdapterKind::Direct { call: inline_flag },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "credentialName",
        kind: AdapterKind::Relational {
            call: credential,
            relation: same_result,
            why: "Synthetic stored credentials identify the selected source by its token.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "billingReplayAllowed",
        kind: AdapterKind::Relational {
            call: billing_replay,
            relation: same_result,
            why: "The temporary replay store represents the model consumed-marker state.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "scrubText",
        kind: AdapterKind::KnownDivergence {
            call: scrub,
            relation: scrub_relation,
            applies: |_| true,
            finding: "P9-DIV-GSERVICE-REDACTION: Rust can fail closed where Lean returns an empty string; otherwise Rust preserves safe text around redacted credentials",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "checkAllowed",
        kind: AdapterKind::Direct { call: allowed },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "validSegment",
        kind: AdapterKind::Direct { call: segment },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "quotaAllowed",
        kind: AdapterKind::Direct { call: quota },
    },
    AdapterEntry {
        module: "Plugins.Google.ServiceOps",
        function: "classifyApiKeysFailure",
        kind: AdapterKind::Direct { call: classify },
    },
];

fn quota(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["value"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let value = crate::canon::decode_i64(&args["value"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(
        noko_plugin_gservice_cli::parse_quota_value(&value.to_string()).is_ok()
    ))
}

fn classify(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["status", "exhausted"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let status = crate::canon::decode_u64(&args["status"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let status =
        u16::try_from(status).map_err(|_| AdapterError::Domain("status exceeds u16".into()))?;
    let exhausted = args["exhausted"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("exhausted".into()))?;
    let result = noko_plugin_gservice_read::classify_api_keys_failure(
        status,
        exhausted.then_some("RESOURCE_EXHAUSTED"),
    );
    use noko_plugin_gservice_read::ApiKeysFailure;
    Ok(json!(match result {
        ApiKeysFailure::RateLimited => "rateLimited",
        ApiKeysFailure::ProviderError => "providerError",
        ApiKeysFailure::ClientError => "clientError",
    }))
}

fn segment(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["value"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let value = args["value"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("value".into()))?;
    let read = noko_plugin_gservice_read::formal_hooks::valid(value);
    let write = noko_plugin_gservice_write::formal_hooks::valid(value);
    let remove = noko_plugin_gservice_remove::formal_hooks::valid(value);
    if read != write || read != remove {
        return Err(AdapterError::Rust("service validators disagree".into()));
    }
    Ok(json!(read))
}

fn allowed(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["flags", "allowed"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let decode = |key: &str| -> Result<Vec<String>, AdapterError> {
        serde_json::from_value(args[key].clone()).map_err(|e| AdapterError::Decode(e.to_string()))
    };
    let flags: std::collections::BTreeMap<String, Option<String>> =
        decode("flags")?.into_iter().map(|s| (s, None)).collect();
    let allowed = decode("allowed")?;
    let allowed: Vec<&str> = allowed.iter().map(String::as_str).collect();
    Ok(json!(
        noko_plugin_gservice_cli::check_allowed(&flags, &allowed).is_ok()
    ))
}

fn scrub(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["text", "token"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let token = args["token"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("token".into()))?;
    if token.is_empty() {
        return Err(AdapterError::Domain("empty token".into()));
    }
    let mut value = args["text"].clone();
    if !value.is_string() {
        return Err(AdapterError::Decode("text".into()));
    }
    match noko_plugin_gservice_cli::formal_hooks::scrub_token(&mut value, token) {
        Ok(()) => Ok(value),
        Err(_)
            if args["text"]
                .as_str()
                .is_some_and(|text| text.contains(token)) =>
        {
            Ok(json!({"redactionFailed": true}))
        }
        Err(error) => Err(AdapterError::Rust(error.to_string())),
    }
}

fn scrub_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    if actual == &json!({"redactionFailed": true}) {
        return args["text"]
            .as_str()
            .zip(args["token"].as_str())
            .is_some_and(|(text, token)| !token.is_empty() && text.contains(token))
            && expected == "";
    }
    let (Some(text), Some(token), Some(actual), Some(expected)) = (
        args["text"].as_str(),
        args["token"].as_str(),
        actual.as_str(),
        expected.as_str(),
    ) else {
        return false;
    };
    if text.contains(token) {
        expected.is_empty() && !actual.contains(token)
    } else {
        actual == expected
    }
}

fn same_result(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}

fn billing_replay(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gservice_admin::{BillingError, formal_hooks, plan_billing_change};
    crate::canon::exact_keys(args, &["tampered", "replay"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let flag = |name: &str| {
        args[name]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    let tampered = flag("tampered")?;
    let replay = flag("replay")?;
    let key = [42_u8; 32];
    let mut plan = plan_billing_change(
        "projects/synthetic",
        "billingAccounts/synthetic",
        "before",
        100,
        60,
        &key,
    )
    .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if tampered {
        plan.billing_account.push('x');
    }
    match formal_hooks::verify_plan(&plan, &key, 101) {
        Err(BillingError::InvalidDigest) if tampered => return Ok(json!(false)),
        Err(e) => return Err(AdapterError::Rust(e.to_string())),
        Ok(()) if tampered => return Err(AdapterError::Rust("tampered plan verified".into())),
        Ok(()) => {}
    }
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let root = std::fs::canonicalize(dir.path()).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let replay_dir = root.join("replay");
    std::fs::create_dir(&replay_dir).map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&replay_dir, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    formal_hooks::consume_plan(&plan, &replay_dir)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if replay {
        return match formal_hooks::consume_plan(&plan, &replay_dir) {
            Err(BillingError::AlreadyConsumed) => Ok(json!(false)),
            Err(e) => Err(AdapterError::Rust(e.to_string())),
            Ok(()) => Err(AdapterError::Rust("plan consumed twice".into())),
        };
    }
    Ok(json!(true))
}

fn credential(args: &Value) -> Result<Value, AdapterError> {
    use noko_google_auth::{
        OAuthClient, SecretString,
        storage::{FsafePrivateStorage, PrivateStorage},
    };
    use noko_plugin_gservice_core::credentials::{
        CredentialSelection, ServiceCredentialProvider, ServiceError,
    };
    use std::sync::Arc;
    crate::canon::exact_keys(args, &["explicit", "canonical", "legacy", "revoked"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let flag = |name: &str| {
        args[name]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let root = std::fs::canonicalize(dir.path()).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let canonical = root.join("canonical");
    let legacy = root.join("legacy");
    let storage = Arc::new(FsafePrivateStorage::default());
    // Report fixture setup failures separately from a missing credential.
    storage
        .exists(&canonical)
        .map_err(|e| AdapterError::Rust(format!("credential fixture storage: {e:?}")))?;
    for (enabled, path, source) in [
        (flag("canonical")?, &canonical, "canonical"),
        (flag("legacy")?, &legacy, "legacy"),
    ] {
        if enabled {
            let content =
                json!({"access_token": source, "refresh_token": "synthetic", "expires_at": 10000})
                    .to_string();
            storage
                .write(path, content.as_bytes())
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
        }
    }
    let mut env = noko_tool_kit::EnvMap::new();
    if flag("explicit")? {
        env.insert("NOKO_GOOGLE_SERVICE_ACCESS_TOKEN".into(), "explicit".into());
    }
    let selection = CredentialSelection {
        storage,
        canonical,
        legacy,
        revoked: flag("revoked")?,
        client_id: String::new(),
        client_secret: SecretString::new(""),
        scope: "synthetic".into(),
        oauth: OAuthClient::default(),
    };
    let provider = match ServiceCredentialProvider::select(&env, None, selection) {
        Ok(provider) => provider,
        Err(ServiceError::InvalidCredential) => return Ok(json!("missing")),
        Err(e) => return Err(AdapterError::Rust(e.to_string())),
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let token = runtime
        .block_on(provider.token(false, 100, tokio_util::sync::CancellationToken::new()))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(token.expose_secret()))
}

fn request_summary(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["tier", "project", "tokenPresent"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let tier = args["tier"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("tier".into()))?;
    let project = args["project"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("project".into()))?;
    let token = if args["tokenPresent"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("tokenPresent".into()))?
    {
        "synthetic"
    } else {
        ""
    };
    let request = match tier {
        "read" => noko_plugin_gservice_read::build_request(
            noko_plugin_gservice_read::ReadOperation::ServicesList { project },
            token,
        )
        .ok(),
        "write" => noko_plugin_gservice_write::build_request(
            noko_plugin_gservice_write::WriteOperation::ServiceEnable {
                project,
                service: "example",
            },
            token,
        )
        .ok(),
        "remove" => noko_plugin_gservice_remove::build_request(
            noko_plugin_gservice_remove::RemoveOperation::ProjectDelete { project },
            token,
        )
        .ok(),
        "quota-read" => noko_plugin_gservice_read::build_request(
            noko_plugin_gservice_read::ReadOperation::QuotaOverrides {
                project,
                service: "example",
                metric: "metric",
                limit: "limit",
            },
            token,
        )
        .ok(),
        "quota-write" => noko_plugin_gservice_write::build_request(
            noko_plugin_gservice_write::WriteOperation::QuotaOverride {
                project,
                service: "example",
                metric: "metric",
                limit: "limit",
                override_id: None,
                value: 1,
            },
            token,
        )
        .ok(),
        "quota-remove" => noko_plugin_gservice_remove::build_request(
            noko_plugin_gservice_remove::RemoveOperation::QuotaOverride {
                project,
                service: "example",
                metric: "metric",
                limit: "limit",
                override_id: "override",
            },
            token,
        )
        .ok(),
        "billing" => noko_plugin_gservice_write::build_request(
            noko_plugin_gservice_write::WriteOperation::ProjectCreate {
                body: json!({}),
                billing_account: Some("synthetic"),
            },
            token,
        )
        .ok(),
        _ => None,
    };
    Ok(json!(request.map_or_else(
        || "invalid".to_owned(),
        |r| format!("{} {}", r.method(), r.uri())
    )))
}
fn iam_project(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["id"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let id = args["id"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("id".into()))?;
    Ok(json!(
        noko_plugin_gservice_read::iam_permissions_path(&format!("projects/{id}")).is_some()
    ))
}
fn inline_flag(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["name", "value"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let name = args["name"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("name".into()))?;
    let value = args["value"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("value".into()))?;
    if name.contains('=') {
        return Err(AdapterError::Domain("flag name contains equals".into()));
    }
    Ok(json!(
        noko_plugin_gservice_cli::parse_flags(&[format!("{name}={value}")]).is_ok()
    ))
}

fn poll_probe(initial: &str) -> Result<Result<String, &'static str>, AdapterError> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let clock = noko_clock::FakeClock::new(chrono::Utc::now());
    Ok(
        runtime.block_on(noko_plugin_gservice_cli::formal_hooks::finish_with(
            initial,
            "synthetic",
            &clock,
            |_request| async { Err("synthetic poll failure") },
        )),
    )
}

fn operation_name(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["name"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let name = args["name"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("name".into()))?;
    match poll_probe(&json!({"name": name}).to_string())? {
        Err("Invalid service operation") => Ok(json!(false)),
        Err("synthetic poll failure") => Ok(json!(true)),
        other => Err(AdapterError::Rust(format!(
            "unexpected polling result: {other:?}"
        ))),
    }
}

fn polling_outcome(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["committed", "pollSucceeded"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let committed = args["committed"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("committed".into()))?;
    let succeeded = args["pollSucceeded"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("pollSucceeded".into()))?;
    if succeeded {
        return match poll_probe(r#"{"done":true}"#)? {
            Ok(_) => Ok(json!("succeeded")),
            other => Err(AdapterError::Rust(format!(
                "unexpected completion: {other:?}"
            ))),
        };
    }
    if !committed {
        return Ok(json!("rejected"));
    }
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let clock = noko_clock::FakeClock::new(chrono::Utc::now());
    let result = runtime.block_on(noko_plugin_gservice_cli::formal_hooks::finish_for_project(
        r#"{"name":"projects/example/operations/x"}"#,
        "synthetic",
        "example",
        &clock,
        |_| async { Err("synthetic poll failure") },
    ));
    match result {
        Err(error)
            if serde_json::from_str::<Value>(&error)
                .ok()
                .is_some_and(|value| value["error_class"] == "outcome_unknown") =>
        {
            Ok(json!("outcomeUnknown"))
        }
        other => Err(AdapterError::Rust(format!(
            "unexpected polling result: {other:?}"
        ))),
    }
}
