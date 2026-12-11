#![forbid(unsafe_code)]
//! Writer CLI dispatch.
use noko_plugin_thread_cli::{WRITER_SCOPES, options, resolve, safe_json, secrets};
use noko_plugin_thread_core::{env::Key, transport::Transport};
use noko_tool_kit::EnvMap;
use tokio_util::sync::CancellationToken;

/// Execute a writer command against an injected environment snapshot.
pub async fn run(args: &[String], env: &EnvMap) -> Result<String, String> {
    run_with_request_map(args, env, |request| request).await
}

async fn run_with_request_map(
    args: &[String],
    env: &EnvMap,
    map: impl FnOnce(http::Request<bytes::Bytes>) -> http::Request<bytes::Bytes>,
) -> Result<String, String> {
    if args.is_empty() || args[0] == "help" || args.iter().any(|a| a == "--help") {
        return Ok(format!(
            "noko-thread-writer\nCommands: scopes, {}",
            noko_plugin_thread_write::COMMANDS.join(", ")
        ));
    }
    if args[0] == "--version" {
        return Ok(noko_buildinfo::build_info().version.into());
    }
    let command = args[0].as_str();
    if command == "scopes" {
        let o = options(&args[1..]).map_err(|e| e.to_string())?;
        let values = secrets(env, &o).map_err(|e| e.to_string())?;
        let output = serde_json::to_string_pretty(WRITER_SCOPES)
            .map_err(|_| "invalid Threads output".to_owned())?;
        return noko_plugin_thread_core::redact::scrub(
            &output,
            &values.iter().map(String::as_str).collect::<Vec<_>>(),
        )
        .map_err(|error| error.to_string());
    }
    if !noko_plugin_thread_write::COMMANDS.contains(&command) {
        return Err("unknown writer command".into());
    }
    let mut o = options(&args[1..]).map_err(|e| e.to_string())?;
    for (name, key) in [
        ("access-token", Key::AccessToken),
        ("client-id", Key::AppId),
        ("client-secret", Key::AppSecret),
        ("redirect-uri", Key::RedirectUri),
        ("code", Key::AuthCode),
    ] {
        if let Some(value) = resolve(&o, env, name, key).map_err(|e| e.to_string())? {
            o.insert(name.into(), value);
        }
    }
    if command == "token-long-lived"
        && !o.contains_key("short-lived-token")
        && let Some(token) = o.get("access-token").cloned()
    {
        o.insert("short-lived-token".into(), token);
    }
    let secret_values = secrets(env, &o).map_err(|e| e.to_string())?;
    let token = o.get("access-token").map_or("", String::as_str);
    let pinned_redirect =
        noko_plugin_thread_core::env::resolve(env, Key::RedirectUri).map_err(|e| e.to_string())?;
    let request = noko_plugin_thread_write::request_for_pinned(command, &o, token, pinned_redirect)
        .map_err(|e| e.to_string())?;
    let bytes = Transport::default()
        .execute(map(request), &CancellationToken::new())
        .await
        .map_err(|e| e.to_string())?;
    safe_json(
        &bytes,
        &secret_values,
        noko_plugin_thread_write::is_token_command(command),
    )
    .map_err(|e| e.to_string())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn writer_help_and_tier_isolation() {
        let env = EnvMap::new();
        assert!(
            run(&["--help".into()], &env)
                .await
                .unwrap()
                .contains("noko-thread-writer")
        );
        assert!(run(&["posts".into()], &env).await.is_err());
        assert!(
            run(&["scopes".into()], &env)
                .await
                .unwrap()
                .contains("threads_basic")
        );
    }
    #[tokio::test]
    async fn exchange_rejects_unpinned_redirect_before_dispatch() {
        let mut env = EnvMap::new();
        env.insert(
            "NOKO_THREADS_REDIRECT_URI".into(),
            "https://example.test/cb".into(),
        );
        let args = [
            "oauth-exchange",
            "--client-id=id",
            "--client-secret=synthetic",
            "--redirect-uri=https://hostile.example/cb",
            "--code=synthetic",
            "--code-verifier=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
        ]
        .map(str::to_owned);
        assert!(
            run_with_request_map(&args, &env, |_| panic!("must not dispatch"))
                .await
                .is_err()
        );
    }
    #[tokio::test]
    async fn disallows_reader_commands() {
        let env = EnvMap::new();
        let reader = [
            "me",
            "posts",
            "post",
            "replies",
            "conversation",
            "mentions",
            "insights",
            "user-insights",
            "publishing-limit",
            "container-status",
            "keyword-search",
            "location-search",
            "location",
            "oembed",
            "profile-lookup",
            "profile-posts",
            "pending-replies",
            "ghost-posts",
            "reposts",
            "token-debug",
        ];
        for command in reader {
            assert!(run(&[command.into()], &env).await.is_err(), "{command}");
        }
        assert!(
            !run(&["--help".into()], &env)
                .await
                .unwrap()
                .to_ascii_lowercase()
                .contains("gateway")
        );
        assert!(!run(&["--version".into()], &env).await.unwrap().is_empty());
    }
    #[tokio::test]
    async fn attached_privacy_options_reach_form_and_bad_tokens_fail() {
        let args = [
            "--user-id=u",
            "--media-type=TEXT",
            "--reply-control=mentioned_only",
            "--ghost-post",
            "--spoiler-media=true",
            "--text=--note=a",
            "--access-token=secret",
        ]
        .map(str::to_owned);
        let parsed = options(&args).unwrap();
        let request = noko_plugin_thread_write::request_for("create", &parsed, "secret").unwrap();
        let body = std::str::from_utf8(request.body()).unwrap();
        let form: std::collections::BTreeMap<_, _> = form_urlencoded::parse(body.as_bytes())
            .into_owned()
            .collect();
        assert_eq!(form["reply_control"], "mentioned_only");
        assert_eq!(form["is_ghost_post"], "true");
        assert_eq!(form["is_spoiler_media"], "true");
        assert_eq!(form["text"], "--note=a");
        for token in ["--=bad", "--", "-x", "stray"] {
            assert!(
                run(&["scopes".into(), token.into()], &EnvMap::new())
                    .await
                    .is_err()
            );
        }
    }
}

#[cfg(test)]
mod wire_tests;
