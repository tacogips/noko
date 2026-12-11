#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use noko_plugin_instagram_cli::Arguments;

/// Validate writer commands before configuration and network access.
pub fn preflight(args: &Arguments) -> Result<bool, &'static str> {
    match args.command.as_slice() {
        [command, subcommand] if command == "config" && subcommand == "validate" => Ok(false),
        [command] if command == "doctor" && args.offline => Ok(false),
        [command, subcommand]
            if command == "subscriptions"
                && matches!(subcommand.as_str(), "subscribe" | "delete") =>
        {
            noko_plugin_instagram_write::require_confirmation(args.yes)?;
            Ok(true)
        }
        [command, ..] if command == "subscriptions" => Err("UNSUPPORTED"),
        [command, ..]
            if matches!(
                command.as_str(),
                "publish"
                    | "upload"
                    | "moderate"
                    | "send"
                    | "template"
                    | "ice-breakers"
                    | "persistent-menu"
                    | "shopping"
            ) =>
        {
            noko_plugin_instagram_write::require_confirmation(args.yes)?;
            Ok(true)
        }
        _ => Err("UNSUPPORTED"),
    }
}

type Mutation<'a> = (
    noko_plugin_instagram_write::service::Operation,
    &'a str,
    Option<&'a str>,
    Option<noko_plugin_instagram_write::schema::Schema>,
    Option<&'a str>,
);

/// Decode a writer command, its target and optional input schema.
fn mutation(command: &[String]) -> Result<Mutation<'_>, &'static str> {
    use noko_plugin_instagram_write::{schema::Schema, service::Operation};
    let (kind, action, target, input, recipient) = match command {
        [kind, action, target, recipient, input] => (
            kind.as_str(),
            action.as_str(),
            target.as_str(),
            Some(input.as_str()),
            Some(recipient.as_str()),
        ),
        [kind, action, target, input] => (
            kind.as_str(),
            action.as_str(),
            target.as_str(),
            Some(input.as_str()),
            None,
        ),
        [kind, action, target] => (kind.as_str(), action.as_str(), target.as_str(), None, None),
        _ => return Err("UNSUPPORTED"),
    };
    let (operation, schema, needs_input) = match (kind, action) {
        ("publish", "create") => (Operation::CreateMedia, None, true),
        ("publish", "publish") => (Operation::PublishMedia, None, true),
        ("moderate", "reply") => (Operation::ReplyComment, None, true),
        ("moderate", "hide") => (Operation::HideComment, None, true),
        ("moderate", "delete") => (Operation::DeleteComment, None, false),
        ("send", "message") => (Operation::SendMessage, None, true),
        ("send", "quick-replies") => (Operation::SendMessage, Some(Schema::QuickReplies), true),
        ("template", "button") => (Operation::SendMessage, Some(Schema::ButtonTemplate), true),
        ("ice-breakers", "set") => (Operation::MessageProfile, Some(Schema::IceBreakers), true),
        ("persistent-menu", "set") => (
            Operation::MessageProfile,
            Some(Schema::PersistentMenu),
            true,
        ),
        ("shopping", "tags") => (
            Operation::UpdateProductTags,
            Some(Schema::ProductTags),
            true,
        ),
        ("shopping", "appeal") => (Operation::SubmitProductAppeal, None, true),
        _ => return Err("UNSUPPORTED"),
    };
    let needs_recipient = matches!(schema, Some(Schema::QuickReplies | Schema::ButtonTemplate));
    if target.is_empty()
        || needs_input != input.is_some()
        || needs_recipient != recipient.is_some()
        || recipient.is_some_and(str::is_empty)
    {
        return Err("INPUT_INVALID");
    }
    Ok((operation, target, input, schema, recipient))
}

fn read_input(
    path: Option<&str>,
    schema: Option<noko_plugin_instagram_write::schema::Schema>,
) -> Result<serde_json::Value, &'static str> {
    use std::io::Read;
    let Some(path) = path else {
        return Ok(serde_json::json!({}));
    };
    let file = std::fs::File::open(path).map_err(|_| "INPUT_INVALID")?;
    let mut bytes = Vec::new();
    file.take((noko_plugin_instagram_write::MAX_JSON_SIZE + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| "INPUT_INVALID")?;
    match schema {
        Some(schema) => noko_plugin_instagram_write::schema::validate(schema, &bytes),
        None => noko_plugin_instagram_write::parse_json(&bytes).map_err(|_| "INPUT_INVALID"),
    }
}

/// Validate confirmation and profile before executing a mutation once.
pub async fn run(
    args: &Arguments,
    env: &noko_tool_kit::EnvMap,
) -> Result<serde_json::Value, (i32, &'static str)> {
    use noko_plugin_instagram_core::transport::LoginMode;
    use noko_plugin_instagram_write::authorization::{MessagingOperation, authorize_messaging};
    let is_mutation = preflight(args).map_err(|code| {
        if code == "CONFIRMATION_REQUIRED" {
            (4, code)
        } else {
            (5, code)
        }
    })?;
    let config = noko_plugin_instagram_cli::load_config(args, env).map_err(|code| (3, code))?;
    let profile = config
        .profile(args.profile.as_deref(), "write")
        .map_err(|code| {
            if code == "CAPABILITY_DENIED" {
                (4, code)
            } else {
                (3, code)
            }
        })?;
    if !is_mutation {
        return Ok(serde_json::json!({"valid": true}));
    }
    if args
        .command
        .first()
        .is_some_and(|command| command == "subscriptions")
    {
        return subscriptions(args, profile, env).await;
    }
    if let [command, uri, path, offset] = args.command.as_slice()
        && command == "upload"
    {
        noko_plugin_instagram_write::validate_rupload_uri(uri).map_err(|_| (5, "INPUT_INVALID"))?;
        let offset = offset.parse::<u64>().map_err(|_| (5, "INPUT_INVALID"))?;
        let token = noko_plugin_instagram_cli::token(profile, env)
            .await
            .map_err(|code| (3, code))?;
        let response = noko_plugin_instagram_write::upload::upload_file(
            uri,
            &token,
            std::path::Path::new(path),
            offset,
            &tokio_util::sync::CancellationToken::new(),
        )
        .await
        .map_err(|code| (5, code))?;
        return scrub_output(&response, &token);
    }
    let (operation, target, input, schema, recipient) =
        mutation(&args.command).map_err(|code| (5, code))?;
    let payload = read_input(input, schema).map_err(|code| (5, code))?;
    let payload = match schema {
        Some(noko_plugin_instagram_write::schema::Schema::QuickReplies) => {
            serde_json::json!({"recipient":{"id":recipient},"message":{"text":payload["text"],"quick_replies":payload["replies"]}})
        }
        Some(noko_plugin_instagram_write::schema::Schema::ButtonTemplate) => {
            serde_json::json!({"recipient":{"id":recipient},"message":{"attachment":{"type":"template","payload":{"template_type":"button","text":payload["text"],"buttons":payload["buttons"]}}}})
        }
        _ => payload,
    };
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
    let get_list = |key| {
        profile
            .fields
            .get(key)
            .and_then(toml::Value::as_array)
            .map(|list| {
                list.iter()
                    .filter_map(toml::Value::as_str)
                    .map(str::to_owned)
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default()
    };
    if matches!(
        args.command.first().map(String::as_str),
        Some("send" | "template" | "ice-breakers" | "persistent-menu")
    ) {
        let operation = if matches!(
            args.command.first().map(String::as_str),
            Some("ice-breakers" | "persistent-menu")
        ) {
            MessagingOperation::Profile
        } else {
            MessagingOperation::Send
        };
        let human_agent =
            payload.get("tag").and_then(serde_json::Value::as_str) == Some("HUMAN_AGENT");
        authorize_messaging(
            mode,
            operation,
            &get_list("scopes"),
            &get_list("features"),
            human_agent,
        )
        .map_err(|code| (4, code))?;
    }
    let token = noko_plugin_instagram_cli::token(profile, env)
        .await
        .map_err(|code| (3, code))?;
    let response =
        noko_plugin_instagram_write::service::WriterService::new(mode, token.to_string())
            .with_authorization(get_list("scopes"), get_list("features"))
            .execute(
                operation,
                target,
                payload,
                &tokio_util::sync::CancellationToken::new(),
            )
            .await
            .map_err(|code| (5, code))?;
    scrub_output(&response, &token)
}

async fn subscriptions(
    args: &Arguments,
    profile: &noko_plugin_instagram_core::config::Credential,
    env: &noko_tool_kit::EnvMap,
) -> Result<serde_json::Value, (i32, &'static str)> {
    use noko_plugin_instagram_core::transport::LoginMode;
    use noko_plugin_instagram_webhook::subscription::{SubscriptionOperation, manage_subscription};
    let account = args.options.get("account").ok_or((3, "CONFIG_INVALID"))?;
    let fields: Vec<&str> = args.fields.iter().map(String::as_str).collect();
    let operation = match args.command.as_slice() {
        [_, action] if action == "subscribe" => {
            if fields.is_empty()
                || fields.iter().any(|field| {
                    !noko_plugin_instagram_webhook::subscription::SUBSCRIPTION_FIELDS
                        .contains(field)
                })
            {
                return Err((3, "CONFIG_INVALID"));
            }
            SubscriptionOperation::Subscribe(&fields)
        }
        [_, action] if action == "delete" && fields.is_empty() => {
            SubscriptionOperation::Unsubscribe
        }
        _ => return Err((3, "CONFIG_INVALID")),
    };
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
    let response = manage_subscription(
        mode,
        account,
        &token,
        operation,
        &tokio_util::sync::CancellationToken::new(),
    )
    .await
    .map_err(|code| (if code == "CONFIG_INVALID" { 3 } else { 5 }, code))?;
    scrub_output(&response, &token)
}

fn scrub_output(
    value: &serde_json::Value,
    credential: &str,
) -> Result<serde_json::Value, (i32, &'static str)> {
    let output = noko_plugin_instagram_core::redact_json(value, &[credential])
        .map_err(|_| (2, "REDACTION_FAILURE"))?;
    let envelope = noko_plugin_instagram_cli::success(output.clone(), None);
    let checked = noko_plugin_instagram_core::redact_json(&envelope, &[credential])
        .map_err(|_| (2, "REDACTION_FAILURE"))?;
    if checked != envelope {
        return Err((2, "REDACTION_FAILURE"));
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn output_envelope_rejects_credential_in_static_key() {
        assert_eq!(
            scrub_output(&serde_json::json!({"value":"safe"}), "ok"),
            Err((2, "REDACTION_FAILURE"))
        );
    }

    #[test]
    fn mutations_require_confirmation_and_reads_are_denied() {
        let mut args = Arguments {
            command: vec!["publish".into()],
            ..Arguments::default()
        };
        assert_eq!(preflight(&args), Err("CONFIRMATION_REQUIRED"));
        args.yes = true;
        assert_eq!(preflight(&args), Ok(true));
        args.command = vec!["account".into(), "123".into()];
        assert_eq!(preflight(&args), Err("UNSUPPORTED"));
        args.command = vec!["subscriptions".into(), "bogus".into()];
        assert_eq!(preflight(&args), Err("UNSUPPORTED"));
    }
}

#[cfg(test)]
mod invocation_tests {
    use super::*;
    #[tokio::test]
    async fn confirmation_precedes_missing_configuration_for_all_mutations() {
        for command in [
            "subscriptions",
            "publish",
            "upload",
            "moderate",
            "send",
            "template",
            "ice-breakers",
            "persistent-menu",
            "shopping",
        ] {
            let args = Arguments {
                command: if command == "subscriptions" {
                    vec![command.into(), "subscribe".into()]
                } else {
                    vec![command.into()]
                },
                ..Arguments::default()
            };
            assert_eq!(
                run(&args, &Default::default()).await,
                Err((4, "CONFIRMATION_REQUIRED"))
            );
        }
    }
    #[tokio::test]
    async fn messaging_without_scopes_is_denied_before_token_resolution() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let config = directory.path().join("config.toml");
        let input = directory.path().join("input.json");
        std::fs::write(&config, "[[credentials]]\nid = \"one\"\nprovider = \"meta-instagram\"\naccess_mode = \"write\"\naccess_token_ref = \"env:MISSING\"\n").expect("config");
        std::fs::write(&input, "{}").expect("input");
        let args = Arguments {
            command: vec![
                "send".into(),
                "message".into(),
                "123".into(),
                input.display().to_string(),
            ],
            config: Some(config.display().to_string()),
            yes: true,
            ..Arguments::default()
        };
        assert_eq!(
            run(&args, &Default::default()).await,
            Err((4, "PERMISSION_DENIED"))
        );
    }
    #[tokio::test]
    async fn unknown_subscription_fields_are_invalid() {
        let profile = noko_plugin_instagram_core::config::Credential {
            id: "one".into(),
            access_mode: "write".into(),
            fields: Default::default(),
        };
        let mut args = Arguments {
            command: vec!["subscriptions".into(), "subscribe".into()],
            fields: vec!["unknown".into()],
            yes: true,
            ..Arguments::default()
        };
        args.options.insert("account".into(), "123".into());
        assert_eq!(
            subscriptions(&args, &profile, &Default::default()).await,
            Err((3, "CONFIG_INVALID"))
        );
    }
    #[test]
    fn strict_commands_and_bounded_payloads() {
        let command = |args: &[&str]| args.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(mutation(&command(&["publish", "create", "123", "input.json"])).is_ok());
        assert!(mutation(&command(&["account", "read", "123"])).is_err());
        assert!(mutation(&command(&["publish", "create", "123"])).is_err());
        let file = tempfile::NamedTempFile::new().expect("temporary file");
        std::fs::write(
            file.path(),
            vec![b' '; noko_plugin_instagram_write::MAX_JSON_SIZE + 1],
        )
        .expect("write");
        assert!(read_input(file.path().to_str(), None).is_err());
    }
}

#[cfg(all(test, feature = "formal-hooks"))]
mod formal_hook_tests {
    #[test]
    fn mutation_hook_tracks_actual_parser() {
        assert!(super::formal_hooks::mutation(&[
            "publish".into(),
            "publish".into(),
            "123".into(),
            "input".into()
        ]));
        assert!(!super::formal_hooks::mutation(&[
            "publish".into(),
            "bogus".into(),
            "123".into()
        ]));
    }
}
