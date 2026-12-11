//! Differential adapters for Instagram admission decisions.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

const MODULE: &str = "Plugins.Social.Instagram";
macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
macro_rules! redaction_entry {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: MODULE, function: $name,
            kind: AdapterKind::KnownDivergence {
                call: $call, relation: redaction_relation, applies: |_| true,
                finding: "P9-DIV-INSTAGRAM-REDACTION: Rust fails closed when redaction cannot guarantee safety, and merges adjacent or overlapping secret matches into one marker.",
            },
        }
    };
}
fn redaction_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    let Some(expected) = expected.as_str() else {
        return false;
    };
    if let Some(output) = actual.get("value").and_then(Value::as_str) {
        if output == expected {
            return true;
        }
        // Rust merges adjacent matched spans; Lean replaces each match in turn.
        let mut collapsed = expected.to_owned();
        while collapsed.contains("[REDACTED][REDACTED]") {
            collapsed = collapsed.replace("[REDACTED][REDACTED]", "[REDACTED]");
        }
        if output == collapsed {
            return true;
        }
        let secrets: Vec<&str> = if let Some(secret) = args["secret"].as_str() {
            vec![secret]
        } else if let Some(values) = args["secrets"].as_array() {
            values.iter().filter_map(Value::as_str).collect()
        } else {
            return false;
        };
        // Rust performs another pass when a replacement joins fragments into a secret.
        return secrets.iter().any(|secret| {
            !secret.is_empty()
                && expected.contains(secret)
                && output == expected.replace(secret, "[REDACTED]")
        });
    }
    if actual.get("suppressed") != Some(&Value::Bool(true)) {
        return false;
    }
    let secrets: Vec<&str> = if let Some(secret) = args["secret"].as_str() {
        vec![secret]
    } else if let Some(values) = args["secrets"].as_array() {
        values.iter().filter_map(Value::as_str).collect()
    } else {
        return false;
    };
    // This tag represents a real RedactionFailure, not an adapter decode error.
    // Only relate it when the model actually performed a replacement or retained
    // a registered secret; otherwise the rejection remains a mismatch.
    expected.contains("[REDACTED]")
        || secrets
            .iter()
            .any(|s| !s.is_empty() && expected.contains(s))
}

pub const ENTRIES: &[AdapterEntry] = &[
    direct!("safeCursor", safe_cursor),
    direct!("readPlanPath", read_plan_path),
    redaction_entry!("redactTokens", redact_tokens),
    direct!("configProfileSelect", config_profile_select),
    direct!("servicePath", service_path),
    direct!("webhookDecodeAllowed", webhook_decode_allowed),
    direct!("readMediaPath", read_media_path),
    direct!("configProfileAllowed", config_profile_allowed),
    direct!("schemaListAllowed", schema_list_allowed),
    direct!("deleteRequestPath", delete_request_path),
    direct!("authenticatedDecodeAllowed", authenticated_decode_allowed),
    direct!("graphScheme", graph_scheme),
    direct!("readDecodeAllowed", read_decode_allowed),
    direct!("productTagsAllowed", product_tags_allowed),
    direct!("subscriptionAllowed", subscription_allowed),
    direct!("configSecretAllowed", config_secret_allowed),
    direct!("readPlanAllowed", read_plan_allowed),
    direct!("mutationAllowed", mutation_allowed),
    direct!("writerPreflight", writer_preflight),
    direct!("readerPreflight", reader_preflight),
    redaction_entry!("redactSingle", redact_single),
    direct!("ruploadAllowed", rupload_allowed),
    direct!("identifierAllowed", identifier_allowed),
    direct!("pagingAllowed", paging_allowed),
    direct!("duplicateOptionsAllowed", duplicate_options_allowed),
    direct!("challengeResponse", challenge_response),
    direct!("signatureAllowed", signature_allowed),
    direct!("messagingAllowed", messaging_allowed),
    direct!("confirmationAllowed", confirmation_allowed),
    direct!("jsonAllowed", json_allowed),
    direct!("readerProfileAllowed", reader_profile_allowed),
];
fn string<'a>(v: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    v[key]
        .as_str()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn boolean(v: &Value, key: &str) -> Result<bool, AdapterError> {
    v[key]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn nat(v: &Value, key: &str) -> Result<usize, AdapterError> {
    let n = crate::canon::decode_u64(&v[key]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    usize::try_from(n).map_err(|_| AdapterError::Domain(key.into()))
}
fn strings(v: &Value, key: &str) -> Result<Vec<String>, AdapterError> {
    v[key]
        .as_array()
        .ok_or_else(|| AdapterError::Decode(key.into()))?
        .iter()
        .map(|x| {
            x.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode(key.into()))
        })
        .collect()
}
fn safe_cursor(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_plugin_instagram_core::safe_cursor(string(
        v, "cursor"
    )?)))
}
fn challenge_response(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_instagram_webhook::challenge_response(
            string(v, "mode")?,
            string(v, "expected")?,
            string(v, "supplied")?,
            "challenge"
        )
        .is_ok()
    ))
}
fn signature_allowed(v: &Value) -> Result<Value, AdapterError> {
    let size = nat(v, "bodySize")?;
    if size > noko_plugin_instagram_webhook::MAX_BODY_SIZE + 1 {
        return Err(AdapterError::Domain("bodySize".into()));
    }
    let body = vec![b'x'; size];
    let signature = string(v, "signature")?;
    let expected = ring::hmac::sign(
        &ring::hmac::Key::new(ring::hmac::HMAC_SHA256, b"test-key"),
        &body,
    );
    let digest = expected
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    let mac_ok = signature
        .strip_prefix("sha256=")
        .is_some_and(|s| s.eq_ignore_ascii_case(&digest));
    if boolean(v, "macOk")? != mac_ok {
        return Err(AdapterError::Domain(
            "macOk does not match signature".into(),
        ));
    }
    Ok(json!(noko_plugin_instagram_webhook::verify_signature(
        b"test-key",
        &body,
        signature
    )))
}
fn messaging_allowed(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_instagram_core::transport::LoginMode;
    use noko_plugin_instagram_write::authorization::{MessagingOperation, authorize_messaging};
    let login = match string(v, "login")? {
        "instagram" => LoginMode::Instagram,
        "facebook" => LoginMode::Facebook,
        _ => return Err(AdapterError::Domain("login".into())),
    };
    let operation = if boolean(v, "privateReply")? {
        MessagingOperation::PrivateReply
    } else {
        MessagingOperation::Send
    };
    Ok(json!(
        authorize_messaging(
            login,
            operation,
            &strings(v, "scopes")?,
            &strings(v, "features")?,
            boolean(v, "humanAgent")?
        )
        .is_ok()
    ))
}
fn confirmation_allowed(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_instagram_write::require_confirmation(boolean(v, "confirmed")?).is_ok()
    ))
}
fn json_allowed(v: &Value) -> Result<Value, AdapterError> {
    let count = nat(v, "byteCount")?;
    if count > noko_plugin_instagram_write::MAX_JSON_SIZE + 1 || count == 0 {
        return Err(AdapterError::Domain("byteCount".into()));
    }
    let mut body = vec![b' '; count];
    body[0] = if boolean(v, "syntaxValid")? {
        b'0'
    } else {
        b'['
    };
    Ok(json!(
        noko_plugin_instagram_write::parse_json(&body).is_ok()
    ))
}
fn reader_profile_allowed(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_instagram_cli_reader::authorize_profile(string(v, "accessMode")?).is_ok()
    ))
}

fn identifier_allowed(v: &Value) -> Result<Value, AdapterError> {
    let options = std::collections::BTreeMap::from([(
        "media-id".to_owned(),
        string(v, "identifier")?.to_owned(),
    )]);
    Ok(json!(
        noko_plugin_instagram_read::operations::plan_operation(
            &["media".into(), "get".into()],
            &options,
            None
        )
        .is_ok()
    ))
}
fn paging_allowed(v: &Value) -> Result<Value, AdapterError> {
    let options =
        std::collections::BTreeMap::from([("limit".to_owned(), nat(v, "limit")?.to_string())]);
    Ok(json!(
        noko_plugin_instagram_read::operations::plan_operation(
            &["media".into(), "list".into()],
            &options,
            Some("123")
        )
        .is_ok()
    ))
}
fn duplicate_options_allowed(v: &Value) -> Result<Value, AdapterError> {
    let count = nat(v, "count")?;
    if count > 1000 {
        return Err(AdapterError::Domain("count".into()));
    }
    let args = (0..count)
        .flat_map(|_| ["--profile".to_owned(), "valid".to_owned()])
        .collect::<Vec<_>>();
    Ok(json!(noko_plugin_instagram_cli::scan(&args).is_ok()))
}

fn rupload_allowed(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_instagram_write::validate_rupload_uri(string(v, "raw")?).is_ok()
    ))
}

fn redact_single(v: &Value) -> Result<Value, AdapterError> {
    let result = noko_plugin_instagram_core::redact(string(v, "message")?, &[string(v, "secret")?]);
    Ok(match result {
        Ok(value) => json!({"value": value}),
        Err(_) => json!({"suppressed": true}),
    })
}

fn writer_preflight(v: &Value) -> Result<Value, AdapterError> {
    let args = noko_plugin_instagram_cli::Arguments {
        command: strings(v, "command")?,
        offline: boolean(v, "offline")?,
        yes: boolean(v, "confirmed")?,
        ..Default::default()
    };
    let result = match noko_plugin_instagram_cli_writer::preflight(&args) {
        Ok(false) => "diagnostic",
        Ok(true) => "mutation",
        Err("CONFIRMATION_REQUIRED") => "confirmation",
        Err(_) => "unsupported",
    };
    Ok(json!(result))
}
fn reader_preflight(v: &Value) -> Result<Value, AdapterError> {
    let args = noko_plugin_instagram_cli::Arguments {
        command: strings(v, "command")?,
        offline: boolean(v, "offline")?,
        ..Default::default()
    };
    Ok(json!(
        noko_plugin_instagram_cli_reader::preflight(&args).is_ok()
    ))
}

fn mutation_allowed(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_instagram_cli_writer::formal_hooks::mutation(&strings(v, "command")?)
    ))
}

fn read_plan_allowed(v: &Value) -> Result<Value, AdapterError> {
    let cursor = match &v["cursor"] {
        Value::Null => None,
        Value::String(s) => Some(s.as_str()),
        _ => return Err(AdapterError::Decode("cursor".into())),
    };
    Ok(json!(
        noko_plugin_instagram_read::ReaderService::plan(
            noko_plugin_instagram_read::ReadOperation::Media,
            string(v, "identifier")?,
            cursor
        )
        .is_ok()
    ))
}

fn config_secret_allowed(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_instagram_core::SecretRef::parse(string(v, "value")?).is_ok()
    ))
}
fn subscription_allowed(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_instagram_core::transport::LoginMode;
    use noko_plugin_instagram_webhook::subscription::{
        SubscriptionOperation, subscription_request,
    };
    let fields = if v["fields"].is_null() {
        None
    } else {
        Some(strings(v, "fields")?)
    };
    let refs = fields
        .as_ref()
        .map(|f| f.iter().map(String::as_str).collect::<Vec<_>>());
    let op = match &refs {
        Some(values) => SubscriptionOperation::Subscribe(values),
        None => SubscriptionOperation::List,
    };
    Ok(json!(
        subscription_request(
            LoginMode::Instagram,
            string(v, "account")?,
            string(v, "token")?,
            op
        )
        .is_ok()
    ))
}

fn product_tags_allowed(v: &Value) -> Result<Value, AdapterError> {
    let count = nat(v, "count")?;
    if count > 8 {
        return Err(AdapterError::Domain("count".into()));
    }
    let mut tag = json!({"product_id":string(v,"productId")?});
    if boolean(v, "unknownItem")? {
        tag["__proto__"] = json!("hostile");
    }
    let mut input = json!({"tags":vec![tag;count]});
    if boolean(v, "unknownOuter")? {
        let mut hostile = json!("value");
        for _ in 0..128 {
            hostile = json!({"nested": hostile});
        }
        input["__proto__"] = hostile;
    }
    Ok(json!(
        noko_plugin_instagram_write::schema::validate(
            noko_plugin_instagram_write::schema::Schema::ProductTags,
            input.to_string().as_bytes()
        )
        .is_ok()
    ))
}

fn read_decode_allowed(v: &Value) -> Result<Value, AdapterError> {
    let body = if !boolean(v, "syntaxValid")? {
        "{".to_owned()
    } else if !boolean(v, "isObject")? {
        "[]".to_owned()
    } else if boolean(v, "hasError")? {
        json!({"error":null}).to_string()
    } else {
        json!({"data":[1],"paging":{"after":"cursor"}}).to_string()
    };
    Ok(json!(
        noko_plugin_instagram_read::ReaderService::decode(body.as_bytes()).is_ok()
    ))
}

fn graph_scheme(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_instagram_core::transport::{LoginMode, graph_request};
    let mode = if boolean(v, "instagram")? {
        LoginMode::Instagram
    } else {
        LoginMode::Facebook
    };
    let Ok(request) = graph_request(
        mode,
        http::Method::GET,
        string(v, "path")?,
        "synthetic",
        bytes::Bytes::new(),
    ) else {
        return Ok(Value::Null);
    };
    Ok(json!({
        "scheme": request.uri().scheme_str(),
        "host": request.uri().host(),
        "path": request.uri().path(),
    }))
}

fn authenticated_decode_allowed(v: &Value) -> Result<Value, AdapterError> {
    let size = nat(v, "bodySize")?;
    if !(24..=noko_plugin_instagram_webhook::MAX_BODY_SIZE + 1).contains(&size) {
        return Err(AdapterError::Domain("bodySize".into()));
    }
    let valid = boolean(v, "decoded")?;
    let seed = if valid {
        r#"{"field":"x","value":0}"#
    } else {
        "{"
    };
    let mut body = seed.as_bytes().to_vec();
    body.resize(size, b' ');
    let secret: &[u8] = if boolean(v, "secretNonempty")? {
        b"test-key"
    } else {
        b""
    };
    let digest = ring::hmac::sign(
        &ring::hmac::Key::new(ring::hmac::HMAC_SHA256, secret),
        &body,
    )
    .as_ref()
    .iter()
    .map(|b| format!("{b:02x}"))
    .collect::<String>();
    let signature = string(v, "signature")?;
    let mac_ok = signature
        .strip_prefix("sha256=")
        .is_some_and(|s| s.eq_ignore_ascii_case(&digest));
    if boolean(v, "macOk")? != mac_ok {
        return Err(AdapterError::Domain(
            "macOk does not match signature".into(),
        ));
    }
    Ok(json!(
        noko_plugin_instagram_webhook::verify_and_decode(secret, &body, signature).is_ok()
    ))
}

fn delete_request_path(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_instagram_core::transport::LoginMode;
    use noko_plugin_instagram_write::service::{Operation, WriterService};
    let service = WriterService::new(LoginMode::Instagram, "synthetic".to_owned());
    let payload = if boolean(v, "payloadEmpty")? {
        json!({})
    } else {
        json!({"x":1})
    };
    let result = service.request(Operation::DeleteComment, string(v, "target")?, payload);
    Ok(json!(
        result.ok().map(|request| request.uri().path().to_owned())
    ))
}

fn schema_list_allowed(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_instagram_write::schema::{Schema, validate};
    let count = nat(v, "count")?;
    if count > 15 {
        return Err(AdapterError::Domain("count".into()));
    }
    let (schema, key, mut item, mut input) = match string(v, "schema")? {
        "quick_replies" => (
            Schema::QuickReplies,
            "replies",
            json!({"content_type":"text","title":"Yes","payload":"yes"}),
            json!({"text":"hello"}),
        ),
        "button_template" => (
            Schema::ButtonTemplate,
            "buttons",
            json!({"type":"postback","title":"Yes","payload":"yes"}),
            json!({"kind":"button","text":"hello"}),
        ),
        "ice_breakers" => (
            Schema::IceBreakers,
            "ice_breakers",
            json!({"question":"hello","payload":"yes"}),
            json!({}),
        ),
        "persistent_menu" => (
            Schema::PersistentMenu,
            "items",
            json!({"type":"postback","title":"Yes","payload":"yes"}),
            json!({}),
        ),
        _ => return Err(AdapterError::Domain("schema".into())),
    };
    if boolean(v, "unknownItem")? {
        item["__proto__"] = json!("hostile");
    }
    input[key] = json!(vec![item; count]);
    if boolean(v, "unknownOuter")? {
        input["__proto__"] = json!({"nested":{"key":"value"}});
    }
    Ok(json!(
        validate(schema, input.to_string().as_bytes()).is_ok()
    ))
}

fn config_profile_allowed(v: &Value) -> Result<Value, AdapterError> {
    let values = [
        string(v, "id")?,
        string(v, "provider")?,
        string(v, "accessMode")?,
        string(v, "secretRef")?,
    ];
    if values.iter().any(|value| {
        !value
            .bytes()
            .all(|b| (b' '..=b'~').contains(&b) && b != b'"' && b != b'\\')
    }) {
        return Err(AdapterError::Domain("profile value".into()));
    }
    let entry = format!(
        "[[credentials]]\nid = \"{}\"\nprovider = \"{}\"\naccess_mode = \"{}\"\naccess_token_ref = \"{}\"\n",
        values[0], values[1], values[2], values[3]
    );
    let mut config = entry.clone();
    if boolean(v, "unknownKey")? {
        config.push_str("unknown = \"x\"\n");
    }
    if boolean(v, "duplicateId")? {
        config.push_str(&entry);
    }
    Ok(json!(
        noko_plugin_instagram_core::config::parse(&config).is_ok()
    ))
}

fn read_media_path(v: &Value) -> Result<Value, AdapterError> {
    let cursor = match &v["cursor"] {
        Value::Null => None,
        Value::String(s) => Some(s.as_str()),
        _ => return Err(AdapterError::Decode("cursor".into())),
    };
    Ok(json!(
        noko_plugin_instagram_read::ReaderService::plan(
            noko_plugin_instagram_read::ReadOperation::Media,
            string(v, "identifier")?,
            cursor
        )
        .ok()
        .map(|p| p.path)
    ))
}

fn webhook_decode_allowed(v: &Value) -> Result<Value, AdapterError> {
    let value = if boolean(v, "valueObject")? {
        json!({"reach":7})
    } else {
        json!(1)
    };
    let change = json!({"field":string(v,"field")?,"value":value});
    let body = match string(v, "shape")? {
        "single" => change.to_string(),
        "array" => json!({"changes":[change]}).to_string(),
        "badchanges" => json!({"changes":0}).to_string(),
        "invalid" => "{".to_owned(),
        _ => return Err(AdapterError::Domain("shape".into())),
    };
    Ok(json!(
        noko_plugin_instagram_webhook::decode(body.as_bytes()).is_ok()
    ))
}

fn service_path(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_instagram_core::transport::LoginMode;
    use noko_plugin_instagram_write::service::{Operation, WriterService};
    let (operation, payload) = match string(v, "operation")? {
        "create" => (
            Operation::CreateMedia,
            json!({"image_url":"https://example.com/x"}),
        ),
        "resumable" => (Operation::CreateResumableContainer, json!({})),
        "send" => (
            Operation::SendMessage,
            json!({"recipient":{"id":"123"},"message":{"text":"hello"}}),
        ),
        "privateReply" => (
            Operation::PrivateReply,
            json!({"recipient":{"comment_id":"123"},"message":{"text":"hello"}}),
        ),
        "react" => (
            Operation::React,
            json!({"recipient":{"id":"123"},"sender_action":"react","message_reaction":{"message_id":"1","reaction":"love"}}),
        ),
        "senderAction" => (
            Operation::SenderAction,
            json!({"recipient":{"id":"123"},"sender_action":"typing_on"}),
        ),
        "uploadAttachment" => (
            Operation::UploadAttachment,
            json!({"recipient":{"id":"123"},"message":{"text":"hello"}}),
        ),
        "profile" => (
            Operation::MessageProfile,
            json!({"ice_breakers":[{"question":"hello","payload":"p"}]}),
        ),
        "productTags" => (
            Operation::UpdateProductTags,
            json!({"tags":[{"product_id":"1"}]}),
        ),
        "publish" => (Operation::PublishMedia, json!({"creation_id":"123"})),
        "reply" => (Operation::ReplyComment, json!({"message":"hello"})),
        "hide" => (Operation::HideComment, json!({})),
        "unhide" => (Operation::UnhideComment, json!({})),
        "comments" => (Operation::SetCommentsEnabled, json!({"comments":true})),
        "mention" => (Operation::ReplyMention, json!({})),
        "delete" => (Operation::DeleteComment, json!({})),
        "appeal" => (
            Operation::SubmitProductAppeal,
            json!({"product_id":"123","reason":"reason"}),
        ),
        _ => return Ok(Value::Null),
    };
    let result = WriterService::new(LoginMode::Instagram, "synthetic".to_owned())
        .with_authorization(
            vec![
                "instagram_business_basic".into(),
                "instagram_business_manage_messages".into(),
                "instagram_business_manage_comments".into(),
            ],
            vec![],
        )
        .request(operation, string(v, "target")?, payload);
    Ok(json!(
        result.ok().map(|request| request.uri().path().to_owned())
    ))
}

fn config_profile_select(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_instagram_core::config::{Config, Credential};
    let ids = strings(v, "ids")?;
    let modes = strings(v, "modes")?;
    let optional = |key: &str| -> Result<Option<String>, AdapterError> {
        match &v[key] {
            Value::Null => Ok(None),
            Value::String(s) => Ok(Some(s.clone())),
            _ => Err(AdapterError::Decode(key.into())),
        }
    };
    let credentials = ids
        .into_iter()
        .zip(modes)
        .map(|(id, access_mode)| Credential {
            id,
            access_mode,
            fields: Default::default(),
        })
        .collect();
    let config = Config {
        default_credential: optional("defaultId")?,
        credentials,
    };
    let selected = optional("selectedId")?;
    let result = match config.profile(selected.as_deref(), string(v, "mode")?) {
        Ok(_) => "ok",
        Err(e) => e,
    };
    Ok(json!(result))
}

fn redact_tokens(v: &Value) -> Result<Value, AdapterError> {
    let secrets = strings(v, "secrets")?;
    let refs = secrets.iter().map(String::as_str).collect::<Vec<_>>();
    let result = noko_plugin_instagram_core::redact(string(v, "message")?, &refs);
    Ok(match result {
        Ok(value) => json!({"value": value}),
        Err(_) => json!({"suppressed": true}),
    })
}

fn read_plan_path(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_instagram_read::{ReadOperation, ReaderService};
    let Some(operation) = ReadOperation::parse(string(v, "operation")?) else {
        return Ok(Value::Null);
    };
    let cursor = match &v["cursor"] {
        Value::Null => None,
        Value::String(s) => Some(s.as_str()),
        _ => return Err(AdapterError::Decode("cursor".into())),
    };
    Ok(json!(
        ReaderService::plan(operation, string(v, "identifier")?, cursor)
            .ok()
            .map(|request| request.path)
    ))
}
