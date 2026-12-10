//! Differential projections of Threads validation decisions.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};
use std::collections::BTreeMap;
const MODULE: &str = "Plugins.Social.Threads";
macro_rules! entry {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
macro_rules! projection {
    ($name:literal, $call:ident, $why:literal) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Relational {
                call: $call,
                relation: projected_decision_matches,
                why: $why,
            },
        }
    };
}
fn projected_decision_matches(_: &Value, lean: &Value, rust: &Value) -> bool {
    lean == rust
}
fn path_precheck_matches(_: &Value, rust: &Value, lean: &Value) -> bool {
    // URL joining and origin pinning can reject additional paths after prechecking.
    lean == &json!(true) || rust == &json!(false)
}
pub const ENTRIES: &[AdapterEntry] = &[
    projection!(
        "originPinned",
        origin_pinned,
        "Checks origin and version path on accepted authenticated requests; rejected paths satisfy the invariant."
    ),
    projection!(
        "cliOptionAccepted",
        cli_option_accepted,
        "Classifies a single CLI argument."
    ),
    projection!(
        "cliResolve",
        cli_resolve,
        "Resolves the access-token flag and both environment spellings."
    ),
    projection!(
        "safeJsonNested",
        safe_json_nested,
        "Compares the recursively scrubbed value."
    ),
    projection!(
        "writerMethod",
        writer_method,
        "Supplies valid writer options and projects the HTTP method."
    ),
    projection!(
        "webhookJson",
        webhook_json,
        "Supplies representative valid or malformed JSON payloads."
    ),
    projection!(
        "formAllowed",
        form_allowed,
        "Constructs a publishing form with media type and optional reply control."
    ),
    projection!(
        "scrubProjection",
        scrub_projection,
        "Constructs nested JSON and projects the scrubbed value for simple ASCII fixtures."
    ),
    entry!("webhookSignaturePolicy", webhook_signature_policy),
    entry!("authPolicy", auth_policy),
    entry!("publishingPolicy", publishing_policy),
    AdapterEntry {
        module: MODULE,
        function: "pathPrecheck",
        kind: AdapterKind::Relational {
            call: path_precheck,
            relation: path_precheck_matches,
            why: "Authenticated requests may additionally reject paths during URL joining and origin checks.",
        },
    },
    projection!(
        "pageAllowed",
        page_allowed,
        "Projects optional cursors into concrete cursor strings."
    ),
    projection!(
        "fieldsAllowed",
        fields_allowed,
        "Joins nonempty comma- and whitespace-free field tokens into the production comma-separated input."
    ),
    entry!("webhookAllowed", webhook_allowed),
    projection!(
        "envAllowed",
        env_allowed,
        "Materializes the canonical and legacy environment values."
    ),
    projection!(
        "readerMethod",
        reader_method,
        "Supplies required fixed reader options and projects the HTTP method."
    ),
    entry!("tokenCommand", token_command),
    projection!(
        "pollAllowed",
        poll_allowed,
        "Joins comma-free poll choices into the production form."
    ),
    projection!(
        "safeJsonLeaf",
        safe_json_leaf,
        "Compares the recursively scrubbed value."
    ),
    projection!(
        "authStateIncluded",
        auth_state_included,
        "Projects whether the generated authorization URL contains state."
    ),
];
fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    v[k].as_str().ok_or_else(|| AdapterError::Decode(k.into()))
}
fn bit(v: &Value, k: &str) -> Result<bool, AdapterError> {
    v[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()))
}
fn page_allowed(v: &Value) -> Result<Value, AdapterError> {
    let limit = if v["limit"].is_null() {
        None
    } else {
        Some(
            u32::try_from(
                v["limit"]
                    .as_u64()
                    .ok_or_else(|| AdapterError::Decode("limit".into()))?,
            )
            .map_err(|_| AdapterError::Domain("limit".into()))?,
        )
    };
    Ok(json!(
        noko_plugin_thread_core::PageQuery {
            before: bit(v, "before")?.then(|| "cursor".into()),
            after: bit(v, "after")?.then(|| "cursor".into()),
            limit
        }
        .validate()
        .is_ok()
    ))
}
fn strings<'a>(v: &'a Value, k: &str) -> Result<Vec<&'a str>, AdapterError> {
    v[k].as_array()
        .ok_or_else(|| AdapterError::Decode(k.into()))?
        .iter()
        .map(|x| x.as_str().ok_or_else(|| AdapterError::Decode(k.into())))
        .collect()
}
fn fields_allowed(v: &Value) -> Result<Value, AdapterError> {
    let fields = strings(v, "fields")?;
    let allowed = strings(v, "allowed")?;
    Ok(json!(
        noko_plugin_thread_core::parse_fields(&fields.join(","), &allowed).is_ok()
    ))
}
fn webhook_allowed(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_thread_core::local::webhook_verify(
            string(v, "mode")?,
            string(v, "presented")?,
            string(v, "expected")?,
            "challenge"
        )
        .is_ok()
    ))
}
fn env_allowed(v: &Value) -> Result<Value, AdapterError> {
    let mut env = noko_tool_kit::EnvMap::new();
    for (key, name) in [
        ("primary", "NOKO_THREADS_ACCESS_TOKEN"),
        ("legacy", "THREADS_ACCESS_TOKEN"),
    ] {
        if let Some(value) = v[key].as_str() {
            env.insert(name.into(), value.into());
        }
    }
    Ok(json!(
        noko_plugin_thread_core::env::resolve(&env, noko_plugin_thread_core::env::Key::AccessToken)
            .is_ok()
    ))
}
fn reader_method(v: &Value) -> Result<Value, AdapterError> {
    let mut opts = BTreeMap::new();
    for name in [
        "user-id",
        "media-id",
        "container-id",
        "location-id",
        "query",
        "url",
        "username",
        "metrics",
        "input-token",
        "app-access-token",
    ] {
        opts.insert(name.to_owned(), "123".to_owned());
    }
    Ok(json!(
        noko_plugin_thread_read::request_for(string(v, "command")?, &opts, "token")
            .ok()
            .map(|r| r.method().as_str().to_owned())
    ))
}
fn token_command(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_plugin_thread_write::is_token_command(string(
        v, "command"
    )?)))
}

fn poll_allowed(v: &Value) -> Result<Value, AdapterError> {
    let opts = BTreeMap::from([
        ("media-type".to_owned(), "TEXT".to_owned()),
        ("poll-options".to_owned(), strings(v, "options")?.join(",")),
    ]);
    Ok(json!(
        noko_plugin_thread_core::publishing::CreatePostRequest { options: &opts }
            .form()
            .is_ok()
    ))
}
fn safe_json_leaf(v: &Value) -> Result<Value, AdapterError> {
    let key = string(v, "key")?;
    let body = json!({"nested": {key: string(v,"value")?}});
    let rendered =
        noko_plugin_thread_cli::safe_json(body.to_string().as_bytes(), &[], bit(v, "allowTokens")?)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let parsed: Value =
        serde_json::from_str(&rendered).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(parsed["nested"][key].clone())
}
fn auth_state_included(v: &Value) -> Result<Value, AdapterError> {
    let url = noko_plugin_thread_core::local::auth_url_pkce(
        "client",
        "https://example.test/callback",
        &["threads_basic"],
        string(v, "state")?,
        "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
        "https://example.test/callback",
    );
    let Ok(url) = url else {
        return Ok(json!(false));
    };
    Ok(json!(url.split('?').nth(1).is_some_and(|query| {
        query.split('&').any(|pair| pair.starts_with("state="))
    })))
}

fn path_precheck(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_thread_core::request::authenticated(
            http::Method::GET,
            string(v, "path")?,
            &[],
            &[],
            string(v, "token")?,
            &noko_plugin_thread_core::PageQuery::default(),
        )
        .is_ok()
    ))
}

fn webhook_signature_policy(v: &Value) -> Result<Value, AdapterError> {
    let signature = if bit(v, "signatureValid")? {
        "sha256=e287bce848a4e863e22a1742a6d25dc541ac6e4d5bdde582dfe47b7e639bf5c4"
    } else {
        "sha256=0000000000000000000000000000000000000000000000000000000000000000"
    };
    Ok(json!(
        noko_plugin_thread_core::local::verify_webhook_signature(
            b"synthetic",
            br#"{"entry":[]}"#,
            signature
        )
    ))
}
fn auth_policy(v: &Value) -> Result<Value, AdapterError> {
    let redirect = if bit(v, "redirectPinned")? {
        "https://example.test/callback"
    } else {
        "https://hostile.example/callback"
    };
    let state = if bit(v, "statePresent")? { "state" } else { "" };
    let verifier = if bit(v, "pkcePresent")? {
        "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    } else {
        ""
    };
    Ok(json!(
        noko_plugin_thread_core::local::auth_url_pkce(
            "client",
            redirect,
            &["threads_basic"],
            state,
            verifier,
            "https://example.test/callback"
        )
        .is_ok()
    ))
}
fn publishing_policy(v: &Value) -> Result<Value, AdapterError> {
    let number = |key: &str| -> Result<usize, AdapterError> {
        let n = v[key]
            .as_u64()
            .ok_or_else(|| AdapterError::Decode(key.into()))?;
        usize::try_from(n)
            .ok()
            .filter(|n| *n <= 4096)
            .ok_or_else(|| AdapterError::Domain(key.into()))
    };
    let text = "x".repeat(number("textLength")?);
    let _media_count = number("mediaCount")?;
    let children = vec!["child"; number("carouselCount")?].join(",");
    let options = BTreeMap::from([
        ("media-type".to_owned(), "CAROUSEL".to_owned()),
        ("text".to_owned(), text),
        ("children".to_owned(), children),
    ]);
    Ok(json!(
        noko_plugin_thread_core::publishing::CreatePostRequest { options: &options }
            .form()
            .is_ok()
    ))
}

fn scrub_projection(v: &Value) -> Result<Value, AdapterError> {
    let key = string(v, "key")?;
    let value = string(v, "value")?;
    let secret = string(v, "secret")?;
    let body = json!({"outer": {key: value}}).to_string();
    let rendered = noko_plugin_thread_core::redact::scrub(&body, &[secret])
        .map_err(|error| AdapterError::Rust(error.to_string()))?;
    let parsed: Value =
        serde_json::from_str(&rendered).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(parsed["outer"][key].clone())
}

fn form_allowed(v: &Value) -> Result<Value, AdapterError> {
    let mut options =
        BTreeMap::from([("media-type".to_owned(), string(v, "mediaType")?.to_owned())]);
    match string(v, "mediaType")?.to_ascii_uppercase().as_str() {
        "IMAGE" => {
            options.insert("image-url".into(), "https://example.test/image".into());
        }
        "VIDEO" => {
            options.insert("video-url".into(), "https://example.test/video".into());
        }
        "CAROUSEL" => {
            options.insert("children".into(), "one,two".into());
        }
        _ => {}
    }
    if let Some(reply) = v["replyControl"].as_str() {
        options.insert("reply-control".to_owned(), reply.to_owned());
    } else if !v["replyControl"].is_null() {
        return Err(AdapterError::Decode("replyControl".into()));
    }
    Ok(json!(
        noko_plugin_thread_core::publishing::CreatePostRequest { options: &options }
            .form()
            .is_ok()
    ))
}

fn safe_json_nested(v: &Value) -> Result<Value, AdapterError> {
    let key = string(v, "key")?;
    let depth = v["depth"]
        .as_u64()
        .ok_or_else(|| AdapterError::Decode("depth".into()))?;
    if !(1..=8).contains(&depth) {
        return Err(AdapterError::Domain("depth".into()));
    }
    let mut body = json!({key: string(v, "value")?});
    for _ in 0..depth {
        body = json!({"nested": [body]});
    }
    let rendered = noko_plugin_thread_cli::safe_json(body.to_string().as_bytes(), &[], false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut parsed: Value =
        serde_json::from_str(&rendered).map_err(|e| AdapterError::Rust(e.to_string()))?;
    for _ in 0..depth {
        parsed = parsed["nested"][0].clone();
    }
    Ok(parsed[key].clone())
}
fn writer_method(v: &Value) -> Result<Value, AdapterError> {
    let mut opts = BTreeMap::new();
    for name in [
        "user-id",
        "media-id",
        "reply-id",
        "creation-id",
        "client-id",
        "client-secret",
        "redirect-uri",
        "code",
        "short-lived-token",
        "access-token",
    ] {
        opts.insert(name.to_owned(), "123".to_owned());
    }
    let redirect = "https://example.test/callback";
    opts.insert("redirect-uri".into(), redirect.into());
    opts.insert("media-type".into(), "TEXT".into());
    opts.insert("code-verifier".into(), "a".repeat(43));
    Ok(json!(
        noko_plugin_thread_write::request_for_pinned(
            string(v, "command")?,
            &opts,
            "token",
            Some(redirect)
        )
        .ok()
        .map(|r| r.method().as_str().to_owned())
    ))
}
fn webhook_json(v: &Value) -> Result<Value, AdapterError> {
    let bytes: &[u8] = if bit(v, "syntaxValid")? {
        br#"{"entry":[{"unknown":1}]}"#
    } else {
        b"{"
    };
    Ok(json!(
        noko_plugin_thread_core::local::webhook_parse(bytes).is_ok()
    ))
}

fn cli_option_accepted(v: &Value) -> Result<Value, AdapterError> {
    let arg = string(v, "arg")?.to_owned();
    let mut args = vec![arg];
    // The model projects token acceptance before checking a following value.
    // Supply one only for a bare long flag so the production parser can
    // validate the token without turning a missing value into a syntax error.
    if matches!(
        noko_cliargs::classify_arg(&args[0]),
        noko_cliargs::Token::LongFlag(_)
    ) {
        args.push("value".to_owned());
    }
    Ok(json!(noko_plugin_thread_cli::options(&args).is_ok()))
}
fn cli_resolve(v: &Value) -> Result<Value, AdapterError> {
    let mut env = noko_tool_kit::EnvMap::new();
    for (field, name) in [
        ("primary", "NOKO_THREADS_ACCESS_TOKEN"),
        ("legacy", "THREADS_ACCESS_TOKEN"),
    ] {
        if let Some(value) = v[field].as_str() {
            env.insert(name.into(), value.into());
        }
    }
    let mut opts = BTreeMap::new();
    if let Some(value) = v["flag"].as_str() {
        opts.insert("access-token".into(), value.into());
    }
    match noko_plugin_thread_cli::resolve(
        &opts,
        &env,
        "access-token",
        noko_plugin_thread_core::env::Key::AccessToken,
    ) {
        Ok(value) => Ok(json!({"valid":true,"value":value})),
        Err(_) => Ok(json!({"valid":false,"value":null})),
    }
}

fn origin_pinned(v: &Value) -> Result<Value, AdapterError> {
    let result = noko_plugin_thread_core::request::authenticated(
        http::Method::GET,
        string(v, "path")?,
        &[],
        &[],
        "token",
        &noko_plugin_thread_core::PageQuery::default(),
    );
    Ok(json!(result.map_or(true, |request| {
        request.uri().scheme_str() == Some("https")
            && request.uri().host() == Some("graph.threads.com")
            && request.uri().path().starts_with("/v1.0/")
    })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_option_projection_checks_token_before_value() {
        for arg in ["--ok", "--good", "---", "--ok=value"] {
            assert_eq!(
                cli_option_accepted(&json!({"arg": arg})).unwrap(),
                json!(true),
                "{arg}"
            );
        }
        for arg in ["--", "-x", "--bad!"] {
            assert_eq!(
                cli_option_accepted(&json!({"arg": arg})).unwrap(),
                json!(false),
                "{arg}"
            );
        }
    }

    #[test]
    fn oauth_exchange_writer_method_uses_pinned_redirect() {
        assert_eq!(
            writer_method(&json!({"command": "oauth-exchange"})).unwrap(),
            json!("POST")
        );
    }

    #[test]
    fn redaction_marker_is_stable() {
        let args = json!({"key": "access_token", "value": "secret-value", "allowTokens": false});
        assert_eq!(safe_json_leaf(&args).unwrap(), json!("[REDACTED]"));
    }
}
