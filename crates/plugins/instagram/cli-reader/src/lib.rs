#![forbid(unsafe_code)]

use noko_plugin_instagram_cli::Arguments;
use noko_plugin_instagram_read::ReadOperation;

/// Validate reader commands before any provider call.
pub fn preflight(args: &Arguments) -> Result<Option<ReadOperation>, &'static str> {
    match args.command.as_slice() {
        [command, subcommand] if command == "config" && subcommand == "validate" => Ok(None),
        [command] if command == "doctor" && args.offline => Ok(None),
        [command, subcommand]
            if command == "webhooks"
                && matches!(subcommand.as_str(), "decode" | "subscriptions") =>
        {
            Ok(Some(ReadOperation::Account))
        }
        [command, ..] if command == "accounts" => Ok(Some(ReadOperation::Account)),
        [command, ..] if command == "publishing-limit" => Ok(Some(ReadOperation::Account)),
        [command, ..] if command == "live-media" || command == "tagged-media" => {
            Ok(Some(ReadOperation::Media))
        }
        [command, ..] => ReadOperation::parse(command).map(Some).ok_or("UNSUPPORTED"),
        _ => Err("UNSUPPORTED"),
    }
}

/// Enforce the selected profile tier.
pub fn authorize_profile(access_mode: &str) -> Result<(), &'static str> {
    if access_mode == "read" {
        Ok(())
    } else {
        Err("PERMISSION_DENIED")
    }
}

/// Execute an authorized read or an offline diagnostic.
pub async fn run(
    args: &Arguments,
    env: &noko_tool_kit::EnvMap,
) -> Result<noko_plugin_instagram_read::ReadResponse, (i32, &'static str)> {
    use noko_plugin_instagram_core::transport::LoginMode;
    let operation = preflight(args).map_err(|code| (5, code))?;
    let config = noko_plugin_instagram_cli::load_config(args, env).map_err(|code| (3, code))?;
    let profile = config
        .profile(args.profile.as_deref(), "read")
        .map_err(|code| {
            if code == "CAPABILITY_DENIED" {
                (4, code)
            } else {
                (3, code)
            }
        })?;
    let Some(_operation) = operation else {
        return Ok(noko_plugin_instagram_read::ReadResponse {
            data: serde_json::json!({"valid": true}),
            paging: None,
        });
    };
    if args
        .command
        .first()
        .is_some_and(|command| command == "webhooks")
    {
        return webhooks(args, profile, env).await;
    }
    let login = profile
        .fields
        .get("login_type")
        .and_then(toml::Value::as_str)
        .unwrap_or("facebook");
    let messaging = args
        .command
        .first()
        .is_some_and(|command| command == "messaging");
    if messaging {
        let scopes = profile
            .fields
            .get("scopes")
            .and_then(toml::Value::as_array)
            .ok_or((4, "PERMISSION_DENIED"))?;
        let required: &[&str] = match login {
            "facebook" => &[
                "instagram_basic",
                "instagram_manage_messages",
                "pages_manage_metadata",
            ],
            "instagram" => &[
                "instagram_business_basic",
                "instagram_business_manage_messages",
            ],
            _ => return Err((3, "CONFIG_INVALID")),
        };
        if !required
            .iter()
            .all(|required| scopes.iter().any(|value| value.as_str() == Some(*required)))
        {
            return Err((4, "PERMISSION_DENIED"));
        }
    }
    let mut options = args.options.clone();
    if messaging && login == "facebook" {
        options.insert("facebook-login".to_owned(), "true".to_owned());
    }
    if let Some(cursor) = &args.cursor {
        options.insert("after".to_owned(), cursor.clone());
    }
    let default_account = profile
        .fields
        .get(if messaging && login == "facebook" {
            "page_id"
        } else {
            "instagram_user_id"
        })
        .and_then(toml::Value::as_str);
    let planned = noko_plugin_instagram_read::operations::plan_operation(
        &args.command,
        &options,
        default_account,
    )
    .map_err(|code| (if code == "CONFIG_INVALID" { 3 } else { 5 }, code))?;
    let mode = match profile
        .fields
        .get("login_type")
        .and_then(toml::Value::as_str)
        .unwrap_or("facebook")
    {
        "facebook" => LoginMode::Facebook,
        "instagram" => LoginMode::Instagram,
        _ => return Err((3, "CONFIG_INVALID")),
    };
    let mut token_profile = profile.clone();
    if args
        .command
        .first()
        .is_some_and(|command| command == "oembed")
    {
        let allowed = profile
            .fields
            .get("features")
            .and_then(toml::Value::as_array)
            .is_some_and(|features| {
                features
                    .iter()
                    .any(|feature| feature.as_str() == Some("oembed"))
            });
        let reference = profile
            .fields
            .get("oembed_access_token_ref")
            .cloned()
            .ok_or((4, "PERMISSION_DENIED"))?;
        if !allowed {
            return Err((4, "PERMISSION_DENIED"));
        }
        token_profile
            .fields
            .insert("access_token_ref".to_owned(), reference);
    }
    let token = noko_plugin_instagram_cli::token(&token_profile, env)
        .await
        .map_err(|code| (3, code))?;
    if args
        .command
        .first()
        .is_some_and(|command| command == "oembed")
    {
        let access_token = noko_plugin_instagram_cli::token(profile, env)
            .await
            .map_err(|code| (3, code))?;
        if *token == *access_token {
            return Err((4, "PERMISSION_DENIED"));
        }
    }
    let mut response = noko_plugin_instagram_read::ReaderService::execute(
        &planned,
        mode,
        &token,
        &tokio_util::sync::CancellationToken::new(),
    )
    .await
    .map_err(|code| (5, code))?;
    let group = args.command.first().map(String::as_str);
    let sub = args.command.get(1).map(String::as_str);
    if group == Some("messaging")
        && sub == Some("messages")
        && args.command.get(2).is_none_or(|v| v == "list")
    {
        let messages = response
            .data
            .get("messages")
            .ok_or((5, "DECODING_FAILED"))?;
        response.paging = messages.get("paging").cloned();
        response.data = messages
            .get("data")
            .cloned()
            .ok_or((5, "DECODING_FAILED"))?;
    } else if group == Some("accounts") && sub == Some("business-discovery") {
        response.data = response
            .data
            .get("business_discovery")
            .cloned()
            .ok_or((5, "DECODING_FAILED"))?;
    } else if group == Some("accounts") && sub == Some("instagram") {
        let accounts = response.data.as_array().ok_or((5, "DECODING_FAILED"))?;
        response.data = serde_json::Value::Array(
            accounts
                .iter()
                .filter_map(|page| page.get("instagram_business_account").cloned())
                .collect(),
        );
    }
    let combined = serde_json::json!({"data": response.data, "paging": response.paging});
    let safe = noko_plugin_instagram_core::redact_json(&combined, &[&token])
        .map_err(|_| (2, "REDACTION_FAILURE"))?;
    response.data = safe.get("data").ok_or((2, "REDACTION_FAILURE"))?.clone();
    let paging = safe.get("paging").ok_or((2, "REDACTION_FAILURE"))?;
    response.paging = (!paging.is_null()).then(|| paging.clone());
    verify_envelope(&response, &token)?;
    Ok(response)
}

async fn webhooks(
    args: &Arguments,
    profile: &noko_plugin_instagram_core::config::Credential,
    env: &noko_tool_kit::EnvMap,
) -> Result<noko_plugin_instagram_read::ReadResponse, (i32, &'static str)> {
    use noko_plugin_instagram_core::transport::LoginMode;
    let (data, credential) = if args.command[1] == "decode" {
        let path = args.options.get("body-file").ok_or((3, "CONFIG_INVALID"))?;
        let signature = args.options.get("signature").ok_or((3, "CONFIG_INVALID"))?;
        let secret = noko_plugin_instagram_cli::resolve_secret(profile, env, "app_secret_ref")
            .await
            .map_err(|code| (3, code))?;
        let path = std::path::Path::new(path);
        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(std::path::Path::new("."));
        let leaf = path
            .file_name()
            .and_then(|v| v.to_str())
            .ok_or((5, "INPUT_INVALID"))?;
        let root = noko_fsafe::Root::open(parent, false, None).map_err(|_| (5, "INPUT_INVALID"))?;
        let body = root
            .read_file(leaf, noko_plugin_instagram_webhook::MAX_BODY_SIZE as u64)
            .map_err(|_| (5, "INPUT_INVALID"))?;
        let changes =
            noko_plugin_instagram_webhook::verify_and_decode(secret.as_bytes(), &body, signature)
                .map_err(|_| (5, "INPUT_INVALID"))?;
        let data = serde_json::to_value(changes).map_err(|_| (5, "DECODING_FAILED"))?;
        let data = noko_plugin_instagram_core::redact_json(&data, &[&secret])
            .map_err(|_| (2, "REDACTION_FAILURE"))?;
        (data, secret)
    } else {
        let account = args
            .options
            .get("account")
            .map(String::as_str)
            .or_else(|| {
                profile
                    .fields
                    .get("instagram_user_id")
                    .and_then(toml::Value::as_str)
            })
            .ok_or((3, "CONFIG_INVALID"))?;
        let mode = match profile
            .fields
            .get("login_type")
            .and_then(toml::Value::as_str)
            .unwrap_or("facebook")
        {
            "facebook" => LoginMode::Facebook,
            "instagram" => LoginMode::Instagram,
            _ => return Err((3, "CONFIG_INVALID")),
        };
        let token = noko_plugin_instagram_cli::token(profile, env)
            .await
            .map_err(|code| (3, code))?;
        let data = list_subscriptions(mode, account, &token)
            .await
            .map_err(|code| (5, code))?;
        let data = noko_plugin_instagram_core::redact_json(&data, &[&token])
            .map_err(|_| (2, "REDACTION_FAILURE"))?;
        (data, token)
    };
    let response = webhook_response(data, args.command[1] == "subscriptions")?;
    verify_envelope(&response, &credential)?;
    Ok(response)
}

fn verify_envelope(
    response: &noko_plugin_instagram_read::ReadResponse,
    credential: &str,
) -> Result<(), (i32, &'static str)> {
    let envelope =
        noko_plugin_instagram_cli::success(response.data.clone(), response.paging.clone());
    let checked = noko_plugin_instagram_core::redact_json(&envelope, &[credential])
        .map_err(|_| (2, "REDACTION_FAILURE"))?;
    if checked != envelope {
        return Err((2, "REDACTION_FAILURE"));
    }
    Ok(())
}

#[cfg(test)]
tokio::task_local! { static SUBSCRIPTION_TEST_ORIGIN: String; }

async fn list_subscriptions(
    mode: noko_plugin_instagram_core::transport::LoginMode,
    account: &str,
    token: &str,
) -> Result<serde_json::Value, &'static str> {
    use noko_plugin_instagram_webhook::subscription::{SubscriptionOperation, manage_subscription};
    #[cfg(test)]
    if let Ok(origin) = SUBSCRIPTION_TEST_ORIGIN.try_with(Clone::clone) {
        let mut request = noko_plugin_instagram_webhook::subscription::subscription_request(
            mode,
            account,
            token,
            SubscriptionOperation::List,
        )?;
        let path = request.uri().path_and_query().ok_or("CONFIG_INVALID")?;
        *request.uri_mut() = format!("{origin}{path}")
            .parse()
            .map_err(|_| "CONFIG_INVALID")?;
        let body = noko_plugin_instagram_core::transport::execute_once(
            request,
            &tokio_util::sync::CancellationToken::new(),
        )
        .await?;
        return serde_json::from_slice(&body).map_err(|_| "DECODING_FAILED");
    }
    manage_subscription(
        mode,
        account,
        token,
        SubscriptionOperation::List,
        &tokio_util::sync::CancellationToken::new(),
    )
    .await
}

fn webhook_response(
    data: serde_json::Value,
    subscriptions: bool,
) -> Result<noko_plugin_instagram_read::ReadResponse, (i32, &'static str)> {
    if subscriptions {
        let mut object = data.as_object().cloned().ok_or((5, "DECODING_FAILED"))?;
        let data = object.remove("data").ok_or((5, "DECODING_FAILED"))?;
        let paging = object.remove("paging");
        Ok(noko_plugin_instagram_read::ReadResponse { data, paging })
    } else {
        Ok(noko_plugin_instagram_read::ReadResponse { data, paging: None })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn subscription_response_splits_data_and_paging() {
        let response = webhook_response(
            serde_json::json!({"data":[{"id":"1"}],"paging":{"next":"cursor"}}),
            true,
        )
        .unwrap();
        assert_eq!(response.data, serde_json::json!([{"id":"1"}]));
        assert_eq!(response.paging, Some(serde_json::json!({"next":"cursor"})));
        assert!(webhook_response(serde_json::json!({}), true).is_err());
    }
    #[test]
    fn reader_rejects_writer_and_write_profile() {
        let args = Arguments {
            command: vec!["publish".into(), "id".into()],
            ..Arguments::default()
        };
        assert_eq!(preflight(&args), Err("UNSUPPORTED"));
        assert!(authorize_profile("write").is_err());
        assert!(authorize_profile("read").is_ok());
    }
}

#[cfg(test)]
mod webhook_tests {
    use super::*;
    use ring::hmac;

    #[test]
    fn output_envelope_rejects_credential_in_static_key() {
        let response = noko_plugin_instagram_read::ReadResponse {
            data: serde_json::json!({"value":"safe"}),
            paging: None,
        };
        assert_eq!(
            verify_envelope(&response, "ok"),
            Err((2, "REDACTION_FAILURE"))
        );
    }

    #[tokio::test]
    async fn subscription_list_through_reader_splits_loopback_response() {
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{method, path},
        };
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/v26.0/123/subscribed_apps"))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                serde_json::json!({"data":[{"id":"app", "message":"before fixture-token after"}],"paging":{"next":"cursor"}}),
            ))
            .expect(1)
            .mount(&server)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let config = dir.path().join("config");
        std::fs::write(&config, "[[credentials]]\nid = \"one\"\nprovider = \"meta-instagram\"\naccess_mode = \"read\"\nlogin_type = \"instagram\"\ninstagram_user_id = \"123\"\naccess_token_ref = \"env:TEST_TOKEN\"\n").unwrap();
        let args = Arguments {
            command: vec!["webhooks".into(), "subscriptions".into()],
            config: Some(config.display().to_string()),
            ..Arguments::default()
        };
        let env = noko_tool_kit::EnvMap::from([("TEST_TOKEN".into(), "fixture-token".into())]);
        let response = SUBSCRIPTION_TEST_ORIGIN
            .scope(server.uri(), run(&args, &env))
            .await
            .unwrap();
        assert_eq!(
            response.data,
            serde_json::json!([{"id":"app", "message":"before [REDACTED] after"}])
        );
        assert_eq!(response.paging, Some(serde_json::json!({"next":"cursor"})));
    }

    #[tokio::test]
    async fn decode_authenticates_and_bounds_input() {
        let dir = tempfile::tempdir().unwrap();
        let config = dir.path().join("config");
        let body_path = dir.path().join("body");
        std::fs::write(&config, "[[credentials]]\nid = \"one\"\nprovider = \"meta-instagram\"\naccess_mode = \"read\"\napp_secret_ref = \"env:TEST_SECRET\"\n").unwrap();
        let body = br#"{"changes":[{"field":"story_insights","value":{"reach":7},"extra":true},{"field":"future","value":{},"new":1}]}"#;
        std::fs::write(&body_path, body).unwrap();
        let digest = hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, b"invented"), body);
        let signature = format!(
            "sha256={}",
            digest
                .as_ref()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
        );
        let mut args = Arguments {
            command: vec!["webhooks".into(), "decode".into()],
            config: Some(config.display().to_string()),
            ..Arguments::default()
        };
        args.options
            .insert("body-file".into(), body_path.display().to_string());
        args.options.insert("signature".into(), signature);
        let mut env = noko_tool_kit::EnvMap::default();
        let missing_ref_config = dir.path().join("missing-ref-config");
        std::fs::write(&missing_ref_config, "[[credentials]]\nid = \"one\"\nprovider = \"meta-instagram\"\naccess_mode = \"read\"\n").unwrap();
        let original_config = args
            .config
            .replace(missing_ref_config.display().to_string());
        assert_eq!(run(&args, &env).await.unwrap_err(), (3, "CONFIG_INVALID"));
        args.config = original_config;
        assert_eq!(run(&args, &env).await.unwrap_err(), (3, "CONFIG_INVALID"));
        env.insert("TEST_SECRET".into(), "invented".into());
        let data = run(&args, &env).await.unwrap().data;
        assert_eq!(data[0]["additional_fields"]["extra"], true);
        assert_eq!(data[1]["additional_fields"]["new"], 1);
        assert_eq!(data[0]["field"], "story_insights");
        assert_eq!(data[0]["value"]["reach"], 7);
        assert_eq!(data[1]["field"], "future");
        let malformed = b"{";
        std::fs::write(&body_path, malformed).unwrap();
        let digest = hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, b"invented"), malformed);
        args.options.insert(
            "signature".into(),
            format!(
                "sha256={}",
                digest
                    .as_ref()
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect::<String>()
            ),
        );
        assert!(run(&args, &env).await.is_err());
        std::fs::write(&body_path, body).unwrap();
        let wrong_digest = hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, b"wrong"), body);
        args.options.insert(
            "signature".into(),
            format!(
                "sha256={}",
                wrong_digest
                    .as_ref()
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect::<String>()
            ),
        );
        assert_eq!(run(&args, &env).await.unwrap_err(), (5, "INPUT_INVALID"));
        let oversized = format!(
            r#"{{"changes":[],"pad":"{}"}}"#,
            "x".repeat(noko_plugin_instagram_webhook::MAX_BODY_SIZE)
        );
        assert!(serde_json::from_str::<serde_json::Value>(&oversized).is_ok());
        let digest = hmac::sign(
            &hmac::Key::new(hmac::HMAC_SHA256, b"invented"),
            oversized.as_bytes(),
        );
        args.options.insert(
            "signature".into(),
            format!(
                "sha256={}",
                digest
                    .as_ref()
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect::<String>()
            ),
        );
        std::fs::write(&body_path, oversized).unwrap();
        assert_eq!(run(&args, &env).await.unwrap_err(), (5, "INPUT_INVALID"));
    }
}
