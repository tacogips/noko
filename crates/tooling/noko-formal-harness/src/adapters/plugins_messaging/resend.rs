use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::{Value, json};

const MODULE: &str = "Plugins.Messaging.Resend";
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "emailFixtureAccepted",
        kind: AdapterKind::Direct {
            call: email_fixture_accepted,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "csvFieldPart",
        kind: AdapterKind::Direct {
            call: csv_field_part,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "verifyHeaders",
        kind: AdapterKind::Direct {
            call: verify_headers,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "writerOperations",
        kind: AdapterKind::Direct {
            call: writer_operations,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "redactExact",
        kind: AdapterKind::Direct { call: redact_exact },
    },
    AdapterEntry {
        module: MODULE,
        function: "issuedSecret",
        kind: AdapterKind::Direct {
            call: issued_secret,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "matchCommand",
        kind: AdapterKind::Direct {
            call: match_command,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "contactPath",
        kind: AdapterKind::Direct { call: contact_path },
    },
    AdapterEntry {
        module: MODULE,
        function: "readerOperations",
        kind: AdapterKind::Direct {
            call: reader_operations,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "verifyWebhook",
        kind: AdapterKind::Direct {
            call: verify_webhook,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "batchLimits",
        kind: AdapterKind::Direct { call: batch_limits },
    },
    AdapterEntry {
        module: MODULE,
        function: "environmentKey",
        kind: AdapterKind::Direct {
            call: environment_key,
        },
    },
];

fn verify_webhook(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["timestamp", "now", "secretValid", "candidates"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let timestamp = v["timestamp"]
        .as_i64()
        .ok_or_else(|| AdapterError::Decode("timestamp".into()))?;
    let now = v["now"]
        .as_i64()
        .ok_or_else(|| AdapterError::Decode("now".into()))?;
    let valid = v["secretValid"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("secretValid".into()))?;
    let candidates = v["candidates"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("candidates".into()))?;
    let key = b"synthetic-signing-key";
    let message = format!("message.{timestamp}.body");
    let good = STANDARD.encode(
        ring::hmac::sign(
            &ring::hmac::Key::new(ring::hmac::HMAC_SHA256, key),
            message.as_bytes(),
        )
        .as_ref(),
    );
    let mut parts = Vec::new();
    for candidate in candidates {
        let pair = candidate
            .as_array()
            .filter(|p| p.len() == 2)
            .ok_or_else(|| AdapterError::Decode("candidate".into()))?;
        let version = pair[0]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("version".into()))?;
        if version.chars().any(char::is_whitespace) || version.contains(',') {
            return Err(AdapterError::Domain(
                "candidate version contains separators".into(),
            ));
        }
        let matches = pair[1]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode("macOk".into()))?;
        parts.push(format!(
            "{version},{}",
            if matches { good.as_str() } else { "YmFk" }
        ));
    }
    let secret = if valid {
        format!("whsec_{}", STANDARD.encode(key))
    } else {
        "invalid".into()
    };
    Ok(json!(noko_plugin_resend_core::webhook::verify(
        &secret,
        "message",
        &timestamp.to_string(),
        b"body",
        &parts.join("  "),
        now
    )))
}

fn batch_limits(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["recipients", "batch"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let recipients = v["recipients"]
        .as_u64()
        .ok_or_else(|| AdapterError::Decode("recipients".into()))?;
    let batch = v["batch"]
        .as_u64()
        .ok_or_else(|| AdapterError::Decode("batch".into()))?;
    if recipients > 101 || batch > 101 {
        return Err(AdapterError::Domain(
            "fixture size exceeds bounded domain".into(),
        ));
    }
    let email = json!({"from":"sender@example.invalid", "to":vec!["recipient@example.invalid"; recipients as usize], "subject":"subject", "text":"body"});
    Ok(json!(
        noko_plugin_resend_write::validate_batch(&json!(vec![email; batch as usize])).is_ok()
    ))
}

fn environment_key(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["explicit", "environment"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let optional = |name: &str| -> Result<Option<&str>, AdapterError> {
        match &v[name] {
            Value::Null => Ok(None),
            Value::String(s) => Ok(Some(s)),
            _ => Err(AdapterError::Decode(name.into())),
        }
    };
    let mut env = noko_plugin_resend_core::auth::EnvMap::new();
    if let Some(value) = optional("environment")? {
        env.insert("RESEND_API_KEY".into(), value.into());
    }
    Ok(json!(noko_plugin_resend_core::auth::environment_key(
        optional("explicit")?,
        &env,
        None
    )))
}

fn reader_operations(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(
        noko_plugin_resend_read::operations()
            .iter()
            .map(|op| json!({"name": op.name, "method": op.method.as_str(), "path": op.path}))
            .collect::<Vec<_>>()
    ))
}

fn match_command(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["words"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let words = v["words"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("words".into()))?
        .iter()
        .map(|v| {
            v.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode("word".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let commands = ["emails", "emails get", "emails attachments get"].map(|name| {
        noko_plugin_resend_cli::Command {
            name,
            summary: "",
            usage: "",
        }
    });
    Ok(json!(
        noko_plugin_resend_cli::match_command(&commands, &words)
            .map(|(command, len)| (command.name, len))
    ))
}

fn contact_path(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["identifier", "segment", "audience"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let optional = |name: &str| -> Result<Option<&str>, AdapterError> {
        match &v[name] {
            Value::Null => Ok(None),
            Value::String(s) if s.is_ascii() => Ok(Some(s)),
            Value::String(_) => Err(AdapterError::Domain("non-ASCII path fixture".into())),
            _ => Err(AdapterError::Decode(name.into())),
        }
    };
    Ok(json!(
        noko_plugin_resend_read::contact_path(
            optional("identifier")?,
            optional("segment")?,
            optional("audience")?
        )
        .ok()
    ))
}

fn redact_exact(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["secret", "encoded"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let secret = v["secret"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("secret".into()))?;
    let encoded = v["encoded"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("encoded".into()))?;
    if (encoded && secret != "key")
        || (!encoded
            && (secret.is_empty()
                || secret.len() > 32
                || !secret.bytes().all(|b| b.is_ascii_digit())))
    {
        return Err(AdapterError::Domain(
            "secret outside redaction fixture domain".into(),
        ));
    }
    let input = if encoded {
        "x%6B%65%79y".to_owned()
    } else {
        format!("x{secret}y")
    };
    let result = noko_plugin_resend_core::redact::redact(&input, Some(secret))
        .map_err(|error| AdapterError::Rust(error.to_string()))?;
    Ok(json!(result))
}

fn issued_secret(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(
        v,
        &[
            "operation",
            "success",
            "redactIssued",
            "field",
            "activeMatches",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let string = |name: &str| {
        v[name]
            .as_str()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    let boolean = |name: &str| {
        v[name]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    if !["api-keys create", "webhooks create", "emails get", ""].contains(&string("operation")?) {
        return Err(AdapterError::Domain(
            "operation outside issued secret fixture domain".into(),
        ));
    }
    let field = string("field")?;
    let secret = match field {
        "token" => "re_issued",
        "signing_secret" => "whsec_issued",
        _ => return Err(AdapterError::Domain("unknown issued secret field".into())),
    };
    let raw = json!({field:secret}).to_string();
    let active = boolean("activeMatches")?.then_some(secret);
    let result = noko_plugin_resend_core::redact::stdout_json(
        &raw,
        active,
        string("operation")?,
        boolean("success")?,
        boolean("redactIssued")?,
    )
    .map_err(|error| AdapterError::Rust(error.to_string()))?;
    let parsed: Value =
        serde_json::from_str(&result).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(parsed[field].clone())
}

fn writer_operations(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(
        noko_plugin_resend_write::operations()
            .iter()
            .map(|op| json!({"name": op.name, "method": op.method.as_str(), "path": op.path}))
            .collect::<Vec<_>>()
    ))
}

fn verify_headers(v: &Value) -> Result<Value, AdapterError> {
    let names = [
        "id",
        "timestamp",
        "signature",
        "webhookId",
        "webhookTimestamp",
        "webhookSignature",
    ];
    crate::canon::exact_keys(
        v,
        &[
            "id",
            "timestamp",
            "signature",
            "webhookId",
            "webhookTimestamp",
            "webhookSignature",
            "now",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let optional = |name: &str| -> Result<Option<&str>, AdapterError> {
        match &v[name] {
            Value::Null => Ok(None),
            Value::String(s) => Ok(Some(s)),
            _ => Err(AdapterError::Decode(name.into())),
        }
    };
    let key = b"synthetic-signing-key";
    let mut headers = http::HeaderMap::new();
    for (index, prefix) in ["svix", "webhook"].iter().enumerate() {
        let id = optional(names[index * 3])?;
        let timestamp = optional(names[index * 3 + 1])?;
        let signature = optional(names[index * 3 + 2])?;
        for (suffix, value) in [
            ("id", id),
            ("timestamp", timestamp),
            ("signature", signature),
        ] {
            if let Some(value) = value {
                let message = format!(
                    "{}.{}.body",
                    id.unwrap_or_default(),
                    timestamp.unwrap_or_default()
                );
                let good = STANDARD.encode(
                    ring::hmac::sign(
                        &ring::hmac::Key::new(ring::hmac::HMAC_SHA256, key),
                        message.as_bytes(),
                    )
                    .as_ref(),
                );
                let value = value.replace("GOOD", &good);
                let name =
                    http::header::HeaderName::from_bytes(format!("{prefix}-{suffix}").as_bytes())
                        .map_err(|e| AdapterError::Decode(e.to_string()))?;
                let value = http::HeaderValue::from_str(&value)
                    .map_err(|e| AdapterError::Domain(e.to_string()))?;
                headers.insert(name, value);
            }
        }
    }
    let now = v["now"]
        .as_i64()
        .ok_or_else(|| AdapterError::Decode("now".into()))?;
    Ok(json!(noko_plugin_resend_core::webhook::verify_headers(
        &format!("whsec_{}", STANDARD.encode(key)),
        &headers,
        b"body",
        now
    )))
}

fn email_fixture_accepted(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["recipient"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let recipient = v["recipient"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("recipient".into()))?;
    if !recipient.is_empty() && recipient.trim().is_empty() {
        return Err(AdapterError::Domain(
            "whitespace-only recipient outside fixture domain".into(),
        ));
    }
    let email = json!({"from":"sender@example.invalid", "to":[recipient], "subject":"subject", "text":"body"});
    Ok(json!(
        noko_plugin_resend_write::validate_email(&email).is_ok()
    ))
}

fn csv_field_part(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["value"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let value = v["value"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("value".into()))?;
    const BOUNDARY: &str = "BOUNDARY";
    if value.contains(BOUNDARY) {
        return Err(AdapterError::Domain("field contains boundary".into()));
    }
    let file_only = noko_plugin_resend_write::multipart_csv("x.csv", b"x", BOUNDARY)
        .map_err(|e| AdapterError::Rust(e.into()))?;
    let combined = noko_plugin_resend_write::multipart_csv_with_fields(
        "x.csv",
        b"x",
        BOUNDARY,
        &[("column_map", value)],
    )
    .map_err(|e| AdapterError::Rust(e.into()))?;
    let prefix = combined
        .strip_suffix(file_only.as_slice())
        .ok_or_else(|| AdapterError::Rust("file part mismatch".into()))?;
    let text = std::str::from_utf8(prefix).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(text))
}
