#![forbid(unsafe_code)]

/// Shared arguments recognized by both tier-specific commands.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Arguments {
    pub command: Vec<String>,
    pub options: std::collections::BTreeMap<String, String>,
    pub config: Option<String>,
    pub profile: Option<String>,
    pub cursor: Option<String>,
    pub fields: Vec<String>,
    pub yes: bool,
    pub offline: bool,
}

/// Parse global options without reading configuration or contacting the provider.
pub fn scan(args: &[String]) -> Result<Arguments, &'static str> {
    let mut result = Arguments::default();
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--offline" => {
                if result.offline {
                    return Err("duplicate option");
                }
                result.offline = true;
            }
            "--yes" => {
                if result.yes {
                    return Err("duplicate option");
                }
                result.yes = true;
            }
            option @ ("--hide-caption" | "--omit-script") => {
                if result
                    .options
                    .insert(option[2..].to_owned(), "true".to_owned())
                    .is_some()
                {
                    return Err("duplicate option");
                }
            }
            option @ ("--config" | "--profile" | "--cursor" | "--after") => {
                index += 1;
                let value = args
                    .get(index)
                    .filter(|v| !v.is_empty() && !v.starts_with("--"))
                    .ok_or("missing option value")?
                    .clone();
                let slot = match option {
                    "--config" => &mut result.config,
                    "--profile" => &mut result.profile,
                    _ => &mut result.cursor,
                };
                if slot.replace(value).is_some() {
                    return Err("duplicate option");
                }
            }
            "--field" => {
                index += 1;
                result.fields.push(
                    args.get(index)
                        .filter(|v| !v.is_empty() && !v.starts_with("--"))
                        .ok_or("missing option value")?
                        .clone(),
                );
            }
            option @ ("--account"
            | "--body-file"
            | "--signature"
            | "--username"
            | "--max-width"
            | "--comments-limit"
            | "--comments-after"
            | "--account-id"
            | "--media-id"
            | "--comment-id"
            | "--metric"
            | "--period"
            | "--query"
            | "--hashtag-id"
            | "--url"
            | "--catalog-id"
            | "--product-id"
            | "--recipient-igsid"
            | "--conversation-id"
            | "--message-id"
            | "--instagram-scoped-user-id"
            | "--limit") => {
                index += 1;
                let value = args
                    .get(index)
                    .filter(|v| !v.is_empty() && !v.starts_with("--"))
                    .ok_or("missing option value")?
                    .clone();
                if result
                    .options
                    .insert(option[2..].to_owned(), value)
                    .is_some()
                {
                    return Err("duplicate option");
                }
            }
            value if value.starts_with("--") => return Err("unknown option"),
            value => result.command.push(value.to_owned()),
        }
        index += 1;
    }
    if result
        .cursor
        .as_deref()
        .is_some_and(|cursor| !noko_plugin_instagram_core::safe_cursor(cursor))
    {
        return Err("invalid cursor");
    }
    Ok(result)
}

/// Construct the common success envelope.
pub fn success(data: serde_json::Value, paging: Option<serde_json::Value>) -> serde_json::Value {
    sorted(serde_json::json!({"ok": true, "data": data, "paging": paging}))
}

/// Construct the common error envelope.
pub fn error(code: &str, message: &str) -> serde_json::Value {
    sorted(serde_json::json!({"ok": false, "error": {"code": code, "message": message}}))
}

fn sorted(mut value: serde_json::Value) -> serde_json::Value {
    value.sort_all_objects();
    value
}

/// Read and validate configuration, using only the supplied environment map.
pub fn load_config(
    args: &Arguments,
    env: &noko_tool_kit::EnvMap,
) -> Result<noko_plugin_instagram_core::config::Config, &'static str> {
    let path = noko_plugin_instagram_core::config::discover(args.config.as_deref(), env)?;
    let text = std::fs::read_to_string(path).map_err(|_| "CONFIG_INVALID")?;
    noko_plugin_instagram_core::config::parse(&text)
}

/// Resolve a profile token from the supplied environment or the kinko process.
pub async fn token(
    profile: &noko_plugin_instagram_core::config::Credential,
    env: &noko_tool_kit::EnvMap,
) -> Result<zeroize::Zeroizing<String>, &'static str> {
    resolve_secret(profile, env, "access_token_ref").await
}

/// Resolve a named profile secret.
pub async fn resolve_secret(
    profile: &noko_plugin_instagram_core::config::Credential,
    env: &noko_tool_kit::EnvMap,
    key: &str,
) -> Result<zeroize::Zeroizing<String>, &'static str> {
    use noko_plugin_instagram_core::SecretRef;
    let raw = profile
        .fields
        .get(key)
        .and_then(toml::Value::as_str)
        .ok_or("CONFIG_INVALID")?;
    let value = match SecretRef::parse(raw)? {
        SecretRef::Env(name) => {
            struct EnvResolver<'a>(&'a noko_tool_kit::EnvMap);
            impl noko_plugin_instagram_core::SecretResolver for EnvResolver<'_> {
                fn resolve(
                    &self,
                    secret: &SecretRef,
                ) -> Result<zeroize::Zeroizing<String>, String> {
                    match secret {
                        SecretRef::Env(name) => self
                            .0
                            .get(name)
                            .cloned()
                            .map(zeroize::Zeroizing::new)
                            .ok_or_else(|| "CONFIG_INVALID".to_owned()),
                        _ => Err("CONFIG_INVALID".to_owned()),
                    }
                }
            }
            use noko_plugin_instagram_core::SecretResolver;
            return EnvResolver(env)
                .resolve(&SecretRef::Env(name))
                .map_err(|_| "CONFIG_INVALID")
                .and_then(|value| {
                    if value.is_empty() {
                        Err("CONFIG_INVALID")
                    } else {
                        Ok(value)
                    }
                });
        }
        SecretRef::Kinko(name) => {
            let client = noko_kinko::KinkoClient::new(
                "kinko".into(),
                std::sync::Arc::new(noko_procrun::SystemProcessRunner),
            );
            client
                .get(&name, tokio_util::sync::CancellationToken::new())
                .await
                .map_err(|_| "CONFIG_INVALID")?
        }
    };
    if value.is_empty() {
        return Err("CONFIG_INVALID");
    }
    Ok(zeroize::Zeroizing::new(value))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn envelopes_print_sorted_keys() {
        assert_eq!(
            success(serde_json::json!({"z": 1, "a": {"y": 2, "b": 3}}), None).to_string(),
            r#"{"data":{"a":{"b":3,"y":2},"z":1},"ok":true,"paging":null}"#
        );
        assert_eq!(
            error("CODE", "text").to_string(),
            r#"{"error":{"code":"CODE","message":"text"},"ok":false}"#
        );
    }
    #[test]
    fn scanner_rejects_duplicate_and_unsafe_options() {
        let args = |a: &[&str]| a.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
        assert!(scan(&args(&["media", "--cursor", "good_="])).is_ok());
        assert!(scan(&args(&["--cursor", "bad/a"])).is_err());
        assert!(scan(&args(&["--yes", "--yes"])).is_err());
        assert!(scan(&args(&["--config"])).is_err());
        let flags = scan(&args(&["oembed", "get", "--hide-caption", "--omit-script"])).unwrap();
        assert_eq!(
            flags.options.get("hide-caption").map(String::as_str),
            Some("true")
        );
        assert_eq!(
            flags.options.get("omit-script").map(String::as_str),
            Some("true")
        );
        assert!(scan(&args(&["--hide-caption", "--hide-caption"])).is_err());
        assert!(
            scan(&args(&[
                "mentions",
                "media",
                "--comments-limit",
                "5",
                "--comments-after",
                "abc"
            ]))
            .is_ok()
        );
    }

    #[test]
    fn scanner_rejects_flags_as_option_values() {
        for option in ["--config", "--field", "--account"] {
            let args = [option.to_owned(), "--yes".to_owned()];
            assert_eq!(scan(&args), Err("missing option value"), "{option}");
        }
    }
}
