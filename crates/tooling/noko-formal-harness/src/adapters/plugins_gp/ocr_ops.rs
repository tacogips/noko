use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "diagnosticBearerContext",
        kind: AdapterKind::Direct {
            call: diagnostic_bearer_context,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "claimsValid",
        kind: AdapterKind::Direct { call: claims_valid },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "trustedTokenUri",
        kind: AdapterKind::Direct {
            call: trusted_token_uri,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "selectProvider",
        kind: AdapterKind::Relational {
            call: select_provider,
            relation: same_provider_choice,
            why: "Synthetic credential values expose the selected scope; absent stored credentials expose fallback.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "discoveryExtraMethodAccepted",
        kind: AdapterKind::Direct {
            call: discovery_extra_method_accepted,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "deleteAllows",
        kind: AdapterKind::Direct {
            call: delete_allows,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "validPathParameter",
        kind: AdapterKind::Direct {
            call: valid_path_parameter,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "diagnosticBearerMessage",
        kind: AdapterKind::Direct {
            call: diagnostic_bearer_message,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "errorEnvelopeOutcome",
        kind: AdapterKind::Direct {
            call: error_envelope_outcome,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "serviceAccountAllowed",
        kind: AdapterKind::Direct {
            call: service_account_allowed,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "diagnosticSensitiveKey",
        kind: AdapterKind::Direct {
            call: diagnostic_sensitive_key,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrOps",
        function: "executableAllows",
        kind: AdapterKind::Direct {
            call: executable_allows,
        },
    },
];
fn diagnostic_bearer_context(a: &Value) -> Result<Value, AdapterError> {
    let word = |name: &str| -> Result<&str, AdapterError> {
        let value = a
            .get(name)
            .and_then(Value::as_str)
            .ok_or_else(|| AdapterError::Decode(name.into()))?;
        if !value.bytes().all(|b| b.is_ascii_alphanumeric())
            || (name == "token" && value.is_empty())
            || (name == "prefix" && value.bytes().any(|b| b == b'b' || b == b'B'))
        {
            return Err(AdapterError::Domain(
                "context requires ASCII alphanumeric words and a nonempty token".into(),
            ));
        }
        Ok(value)
    };
    let raw = json!({"message": format!("{} Bearer {} {}", word("prefix")?, word("token")?, word("suffix")?)}).to_string();
    let sanitized = noko_plugin_gocr_core::sanitize_diagnostic(raw.as_bytes(), &[])
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let parsed: Value =
        serde_json::from_str(&sanitized).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(parsed["message"].clone())
}
fn claims_valid(a: &Value) -> Result<Value, AdapterError> {
    let issued = a
        .get("issued")
        .and_then(Value::as_str)
        .and_then(|v| v.parse::<i64>().ok())
        .filter(|v| *v >= 0 && *v <= i64::MAX - 3600)
        .ok_or_else(|| AdapterError::Domain("issued exceeds signed timestamp range".into()))?;
    let expiry = a
        .get("expiry")
        .and_then(Value::as_str)
        .and_then(|v| v.parse::<u64>().ok())
        .ok_or_else(|| AdapterError::Decode("expiry".into()))?;
    let claims = noko_plugin_gocr_auth::formal_hooks::claims("service@example.invalid", issued)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(u64::try_from(claims.exp).ok() == Some(expiry)))
}
fn same_provider_choice(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn select_provider(a: &Value) -> Result<Value, AdapterError> {
    use noko_google_auth::{
        env::ProfileName,
        error::AuthError,
        storage::{FsafePrivateStorage, GoogleOAuthTokenCodec, ProviderSelection},
    };
    use std::sync::Arc;
    let count = |name: &str| -> Result<u64, AdapterError> {
        let n = a
            .get(name)
            .and_then(Value::as_str)
            .and_then(|s| s.parse::<u64>().ok())
            .ok_or_else(|| AdapterError::Decode(name.into()))?;
        if n > 2 {
            return Err(AdapterError::Domain(
                "at most two credential types per scope".into(),
            ));
        }
        Ok(n)
    };
    let profile_count = count("profileCount")?;
    let product_count = count("productCount")?;
    let mut env = noko_tool_kit::EnvMap::new();
    for (prefix, n, token) in [
        (
            "NOKO_GOOGLE_DOCUMENT_OCR_CREDENTIAL_TEAM",
            profile_count,
            "profile",
        ),
        ("NOKO_GOOGLE_DOCUMENT_OCR", product_count, "product"),
    ] {
        if n >= 1 {
            env.insert(format!("{prefix}_ACCESS_TOKEN"), token.into());
        }
        if n >= 2 {
            env.insert(
                format!("{prefix}_TOKEN_STORE_JSON"),
                json!({"access_token": token}).to_string(),
            );
        }
    }
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let clock = Arc::new(noko_clock::SystemClock);
    let transport = Arc::new(noko_oauth::HttpxOAuthTransport::new());
    let codec = GoogleOAuthTokenCodec::new("client".into(), None, transport.clone(), clock.clone())
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let selection = ProviderSelection {
        explicit: None,
        stored_path: dir.path().join("stored"),
        legacy_path: dir.path().join("legacy"),
        revocation_sentinel: dir.path().join("sentinel"),
        storage: Arc::new(FsafePrivateStorage::default()),
        codec: Arc::new(codec),
        clock,
        cancel: tokio_util::sync::CancellationToken::new(),
    };
    let profile = ProfileName::parse("team").map_err(|e| AdapterError::Rust(e.to_string()))?;
    let oauth =
        noko_google_auth::OAuthClient::new(transport, "https://oauth2.googleapis.com/token");
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let choice = runtime.block_on(async {
        match noko_plugin_gocr_auth::select_ocr_provider(&env, Some(&profile), selection, oauth)
            .await
        {
            Ok((_, provider)) => provider
                .token(false)
                .await
                .map(|token| token.expose_secret().to_owned())
                .map_err(|e| AdapterError::Rust(e.to_string())),
            Err(AuthError::Config) => Ok("conflict".to_owned()),
            Err(AuthError::AuthRequired) => Ok("fallback".to_owned()),
            Err(e) => Err(AdapterError::Rust(e.to_string())),
        }
    })?;
    Ok(json!(choice))
}
fn discovery_extra_method_accepted(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gocr_core::discovery::DiscoveryVersion;
    let extra = a
        .get("extraMethod")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("extraMethod".into()))?;
    let version = DiscoveryVersion::V1;
    let raw = if extra {
        let mut document: Value =
            serde_json::from_str(version.raw()).map_err(|e| AdapterError::Rust(e.to_string()))?;
        let object = document
            .as_object_mut()
            .ok_or_else(|| AdapterError::Rust("discovery document is not an object".into()))?;
        object.insert(
            "methods".into(),
            json!({"syntheticExtraMethod":{"id":"synthetic.extra"}}),
        );
        document.to_string()
    } else {
        version.raw().to_owned()
    };
    Ok(json!(version.verify(raw.as_bytes())))
}
fn delete_allows(a: &Value) -> Result<Value, AdapterError> {
    let method = match a
        .get("cap")
        .and_then(|value| value.get("kind"))
        .and_then(Value::as_str)
    {
        Some("reader") => "GET",
        Some("writer") => "POST",
        Some("deleter") => "DELETE",
        _ => return Err(AdapterError::Decode("cap".into())),
    };
    Ok(json!(noko_plugin_gocr_delete::allows(
        method,
        "synthetic.method"
    )))
}
fn valid_path_parameter(a: &Value) -> Result<Value, AdapterError> {
    let value = a
        .get("value")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("value".into()))?;
    // Location validation is an additional rule in expand_path and is outside
    // this single-parameter predicate's domain.
    if value.split('/').any(|part| part == "locations") {
        return Err(AdapterError::Domain("location resource path".into()));
    }
    let params = std::collections::BTreeMap::from([("x".to_owned(), value.to_owned())]);
    Ok(json!(
        noko_plugin_gocr_core::expand_path("{x}", &params, "global").is_ok()
    ))
}
fn executable(a: &Value, key: &str) -> Result<noko_plugin_gocr_cli::Executable, AdapterError> {
    use noko_plugin_gocr_cli::Executable;
    match a
        .get(key)
        .and_then(|v| v.get("kind"))
        .and_then(Value::as_str)
    {
        Some("ocrReader") => Ok(Executable::Reader),
        Some("ocrWriter") => Ok(Executable::Writer),
        Some("ocrDeleter") => Ok(Executable::Deleter),
        Some("ocrFull") => Ok(Executable::Full),
        _ => Err(AdapterError::Decode(key.into())),
    }
}
fn executable_allows(a: &Value) -> Result<Value, AdapterError> {
    let command = noko_plugin_gocr_cli::Command::Call {
        tier: executable(a, "tier")?,
        method: "test".into(),
        options: vec![],
    };
    Ok(json!(
        noko_plugin_gocr_cli::enforce_executable(executable(a, "executable")?, &command).is_ok()
    ))
}

fn service_account_allowed(a: &Value) -> Result<Value, AdapterError> {
    let email = a
        .get("email")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("email".into()))?;
    let token_uri = a
        .get("tokenUri")
        .ok_or_else(|| AdapterError::Decode("tokenUri".into()))?;
    if !token_uri.is_null() && !token_uri.is_string() {
        return Err(AdapterError::Decode("tokenUri".into()));
    }
    let key = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../sdk/noko-google-auth/tests/fixtures/rs256-test-pkcs8.pem"
    ));
    let raw = json!({"client_email":email, "private_key":key, "token_uri":token_uri});
    Ok(json!(
        noko_plugin_gocr_auth::formal_hooks::service_account_allowed(raw.to_string().as_bytes())
    ))
}
fn trusted_token_uri(a: &Value) -> Result<Value, AdapterError> {
    let token_uri = a
        .get("tokenUri")
        .ok_or_else(|| AdapterError::Decode("tokenUri".into()))?;
    service_account_allowed(&json!({"email":"service@example.invalid", "tokenUri":token_uri}))
}
fn diagnostic_sensitive_key(a: &Value) -> Result<Value, AdapterError> {
    let key = a
        .get("key")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("key".into()))?;
    let mut object = serde_json::Map::new();
    object.insert(key.to_owned(), json!("ordinary value"));
    let raw = Value::Object(object).to_string();
    let result = noko_plugin_gocr_core::sanitize_diagnostic(raw.as_bytes(), &[])
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let parsed: Value =
        serde_json::from_str(&result).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(parsed.get(key) == Some(&json!("[REDACTED]"))))
}

fn diagnostic_bearer_message(a: &Value) -> Result<Value, AdapterError> {
    let token = a
        .get("token")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("token".into()))?;
    if token.is_empty() || !token.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return Err(AdapterError::Domain(
            "token must be nonempty ASCII alphanumeric".into(),
        ));
    }
    let raw = json!({"message": format!("Bearer {token}")}).to_string();
    let sanitized = noko_plugin_gocr_core::sanitize_diagnostic(raw.as_bytes(), &[])
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let parsed: Value =
        serde_json::from_str(&sanitized).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(parsed["message"].clone())
}
fn error_envelope_outcome(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gocr_core::OcrCapability;
    let cap = match a
        .get("cap")
        .and_then(|v| v.get("kind"))
        .and_then(Value::as_str)
    {
        Some("reader") => OcrCapability::Reader,
        Some("writer") => OcrCapability::Writer,
        Some("deleter") => OcrCapability::Deleter,
        _ => return Err(AdapterError::Decode("cap".into())),
    };
    let failure = a
        .get("failure")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("failure".into()))?;
    Ok(
        noko_plugin_gocr_core::error_envelope(cap, failure, "failed")["error"]["outcomeUnknown"]
            .clone(),
    )
}
