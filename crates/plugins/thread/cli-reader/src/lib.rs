#![forbid(unsafe_code)]
//! Reader CLI dispatch.
use noko_plugin_thread_cli::{READER_SCOPES, options, resolve, safe_json, secrets};
use noko_plugin_thread_core::{env::Key, local, redact, transport::Transport};
use noko_tool_kit::EnvMap;
use tokio_util::sync::CancellationToken;

/// Execute a reader command against an injected environment snapshot.
pub async fn run(args: &[String], env: &EnvMap) -> Result<String, String> {
    if args.is_empty() || args[0] == "help" || args.iter().any(|a| a == "--help") {
        return Ok(format!(
            "noko-thread-reader\nCommands: scopes, auth-url, intent-post, intent-follow, webhook-verify, webhook-parse, {}",
            noko_plugin_thread_read::COMMANDS.join(", ")
        ));
    }
    if args[0] == "--version" {
        return Ok(noko_buildinfo::build_info().version.into());
    }
    let command = args[0].as_str();
    let mut o = options(&args[1..]).map_err(|e| e.to_string())?;
    let secret_values = secrets(env, &o).map_err(|e| e.to_string())?;
    let get = |name: &str| {
        o.get(name)
            .filter(|s| !s.is_empty())
            .map(String::as_str)
            .ok_or_else(|| "invalid Threads input".to_owned())
    };
    let result = match command {
        "scopes" => serde_json::to_string_pretty(READER_SCOPES)
            .map_err(|_| "invalid Threads output".to_owned())?,
        "auth-url" => {
            let id = resolve(&o, env, "client-id", Key::AppId)
                .map_err(|e| e.to_string())?
                .ok_or("invalid Threads input")?;
            let redirect = resolve(&o, env, "redirect-uri", Key::RedirectUri)
                .map_err(|e| e.to_string())?
                .ok_or("invalid Threads input")?;
            local::auth_url(
                &id,
                &redirect,
                READER_SCOPES,
                o.get("state").map_or("", String::as_str),
            )
            .map_err(|e| e.to_string())?
        }
        "intent-post" => local::intent_post_options(&o).map_err(|e| e.to_string())?,
        "intent-follow" => local::intent_follow(get("username")?).map_err(|e| e.to_string())?,
        "webhook-verify" => {
            let expected = resolve(&o, env, "expected-token", Key::WebhookVerifyToken)
                .map_err(|e| e.to_string())?
                .ok_or("invalid Threads input")?;
            local::webhook_verify(
                get("mode")?,
                get("verify-token")?,
                &expected,
                get("challenge")?,
            )
            .map_err(|e| e.to_string())?
            .to_owned()
        }
        "webhook-parse" => {
            let data = std::fs::read(get("file")?)
                .map_err(|_| "could not read webhook payload".to_owned())?;
            let value = local::webhook_parse(&data).map_err(|e| e.to_string())?;
            safe_json(
                &serde_json::to_vec(&value).map_err(|_| "invalid Threads input")?,
                &secret_values,
                false,
            )
            .map_err(|e| e.to_string())?
        }
        _ => {
            if !noko_plugin_thread_read::COMMANDS.contains(&command) {
                return Err("unknown reader command".into());
            }
            for (name, key) in [
                ("input-token", Key::InputToken),
                ("app-access-token", Key::AppAccessToken),
            ] {
                if let Some(v) = resolve(&o, env, name, key).map_err(|e| e.to_string())? {
                    o.insert(name.into(), v);
                }
            }
            let token = resolve(&o, env, "access-token", Key::AccessToken)
                .map_err(|e| e.to_string())?
                .unwrap_or_default();
            let request = noko_plugin_thread_read::request_for(command, &o, &token)
                .map_err(|e| e.to_string())?;
            let data = Transport::default()
                .execute(request, &CancellationToken::new())
                .await
                .map_err(|e| e.to_string())?;
            safe_json(&data, &secret_values, false).map_err(|e| e.to_string())?
        }
    };
    Ok(redact::scrub(
        &result,
        &secret_values.iter().map(String::as_str).collect::<Vec<_>>(),
    ))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn reader_help_and_tier_isolation() {
        let env = EnvMap::new();
        assert!(
            run(&["--help".into()], &env)
                .await
                .unwrap()
                .contains("noko-thread-reader")
        );
        let version = run(&["--version".into()], &env).await.unwrap();
        assert!(!version.is_empty());
        assert!(!version.to_ascii_lowercase().contains("gateway"));
        assert!(run(&["publish".into()], &env).await.is_err());
        assert!(
            run(&["scopes".into()], &env)
                .await
                .unwrap()
                .contains("threads_basic")
        );
    }
    #[tokio::test]
    async fn local_commands_and_invalid_input() {
        let mut env = EnvMap::new();
        env.insert("THREADS_ACCESS_TOKEN".into(), "very-secret".into());
        let help = run(&["--help".into()], &env).await.unwrap();
        assert!(!help.to_ascii_lowercase().contains("gateway"));
        let intent = run(
            &["intent-post".into(), "--text".into(), "very-secret".into()],
            &env,
        )
        .await
        .unwrap();
        assert!(!intent.contains("very-secret"));
        let args = [
            "webhook-verify",
            "--mode",
            "subscribe",
            "--verify-token",
            "a",
            "--expected-token",
            "a",
            "--challenge",
            "ok",
        ]
        .map(str::to_owned);
        assert_eq!(run(&args, &env).await.unwrap(), "ok");
        let invalid =
            ["posts", "--user-id", "u", "--before", "a", "--after", "b"].map(str::to_owned);
        assert!(run(&invalid, &env).await.is_err());
    }
    #[tokio::test]
    async fn attached_options_enforce_validation_and_scrubbing() {
        let env = EnvMap::new();
        let intent = [
            "intent-post",
            "--text=private-token",
            "--access-token=private-token",
        ]
        .map(str::to_owned);
        assert!(!run(&intent, &env).await.unwrap().contains("private-token"));
        for args in [
            vec![
                "post",
                "--media-id=m",
                "--fields=unknown",
                "--access-token=t",
            ],
            vec!["posts", "--user-id=u", "--limit=101", "--access-token=t"],
            vec![
                "posts",
                "--user-id=u",
                "--before=a",
                "--after=b",
                "--access-token=t",
            ],
            vec![
                "posts",
                "--user-id=u",
                "--fields=id,bad",
                "--access-token=t",
            ],
            vec!["intent-post", "--=bad"],
            vec!["intent-post", "--"],
            vec!["intent-post", "-x"],
            vec!["intent-post", "stray"],
        ] {
            assert!(
                run(
                    &args.into_iter().map(str::to_owned).collect::<Vec<_>>(),
                    &env
                )
                .await
                .is_err()
            );
        }
    }
}
