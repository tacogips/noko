#![forbid(unsafe_code)]

use noko_plugin_instagram_cli::Arguments;
use noko_plugin_instagram_read::ReadOperation;

/// Validate reader commands before any provider call.
pub fn preflight(args: &Arguments) -> Result<Option<ReadOperation>, &'static str> {
    match args.command.as_slice() {
        [command, subcommand] if command == "config" && subcommand == "validate" => Ok(None),
        [command] if command == "doctor" && args.offline => Ok(None),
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
    Ok(response)
}

#[cfg(test)]
mod tests {
    use super::*;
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
