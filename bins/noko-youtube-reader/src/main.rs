#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let command = noko_plugin_youtube_cli::parse_command(&args)
        .and_then(|command| noko_plugin_youtube_cli::enforce_reader(command).map(|()| command));
    match command {
        Ok(noko_plugin_youtube_cli::Command::Help) => println!(
            "Usage: noko-youtube-reader <list|videos|channels|playlist-items|captions|collect|auth>"
        ),
        Ok(noko_plugin_youtube_cli::Command::Version) => {
            println!("noko-youtube-reader {}", env!("CARGO_PKG_VERSION"))
        }
        Ok(noko_plugin_youtube_cli::Command::Read) => read(&args).await,
        Ok(noko_plugin_youtube_cli::Command::Collect) => collect().await,
        Ok(noko_plugin_youtube_cli::Command::Auth) => auth(&args).await,
        Ok(noko_plugin_youtube_cli::Command::Write) => {
            fail("write commands are unavailable in the reader")
        }
        Err(message) => usage_fail(message),
    }
}

async fn read(args: &[String]) {
    let (resource, query) = noko_plugin_youtube_read::parse_read_args(args)
        .unwrap_or_else(|_| usage_fail("invalid read options"));
    let token = access_token().await;
    let pairs: Vec<(&str, &str)> = query
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let (status, body) = noko_plugin_youtube_read::get_resource(
        &noko_plugin_youtube_core::YouTubeTransport::default(),
        resource,
        &token,
        &pairs,
        &tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap_or_else(|_| fail("read request failed"));
    if !status.is_success() {
        fail("provider rejected read request");
    }
    let text = String::from_utf8(body).unwrap_or_else(|_| fail("provider returned invalid UTF-8"));
    print_scrubbed(&text, &token);
}

async fn collect() {
    use std::io::Read;
    let mut payload = Vec::new();
    std::io::stdin()
        .lock()
        .take((noko_plugin_youtube_read::COLLECT_PAYLOAD_LIMIT + 1) as u64)
        .read_to_end(&mut payload)
        .unwrap_or_else(|_| fail("could not read collection input"));
    let env: std::collections::BTreeMap<String, String> = std::env::vars()
        .filter(|(key, _)| noko_plugin_youtube_read::collect_env_allowed(key))
        .collect();
    if !env
        .get("YOUTUBE_GATEWAY_ACCESS_TOKEN")
        .is_some_and(|v| !v.is_empty())
    {
        noko_plugin_youtube_core::auth::ensure_supplied_readonly(
            env.get("YOUTUBE_GATEWAY_TOKEN_STORE_JSON")
                .map(String::as_str),
        )
        .unwrap_or_else(|message| fail(message));
    }
    let token = noko_plugin_youtube_core::auth::supplied_access_token(
        env.get("YOUTUBE_GATEWAY_ACCESS_TOKEN").map(String::as_str),
        env.get("YOUTUBE_GATEWAY_TOKEN_STORE_JSON")
            .map(String::as_str),
    )
    .unwrap_or_else(|message| fail(message));
    let output = noko_plugin_youtube_read::collect::collect(
        &noko_plugin_youtube_core::YouTubeTransport::default(),
        &token,
        &payload,
        &tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap_or_else(|error| match error {
        noko_plugin_youtube_read::ReadError::LimitExceeded => fail("collection limit exceeded"),
        _ => fail("collection request failed"),
    });
    let text = String::from_utf8(output).unwrap_or_else(|_| fail("invalid collection output"));
    print_scrubbed(&text, &token);
}

async fn access_token() -> String {
    use std::path::Path;
    let env: std::collections::BTreeMap<String, String> = std::env::vars().collect();
    let home = env
        .get("HOME")
        .map(Path::new)
        .unwrap_or_else(|| Path::new("."));
    let directory = noko_plugin_youtube_core::store::auth_directory(
        env.get("NOKO_YOUTUBE_AUTH_DIR")
            .filter(|s| !s.is_empty())
            .map(Path::new),
        env.get("YOUTUBE_GATEWAY_AUTH_DIR")
            .filter(|s| !s.is_empty())
            .map(Path::new),
        home,
    );
    let store = noko_plugin_youtube_core::store::TokenStore::new(directory);
    let using_saved = !env
        .get("YOUTUBE_GATEWAY_ACCESS_TOKEN")
        .is_some_and(|v| !v.is_empty())
        && !env
            .get("YOUTUBE_GATEWAY_TOKEN_STORE_JSON")
            .is_some_and(|v| !v.is_empty());
    if !env
        .get("YOUTUBE_GATEWAY_ACCESS_TOKEN")
        .is_some_and(|v| !v.is_empty())
    {
        noko_plugin_youtube_core::auth::ensure_supplied_readonly(
            env.get("YOUTUBE_GATEWAY_TOKEN_STORE_JSON")
                .map(String::as_str),
        )
        .unwrap_or_else(|message| fail(message));
    }
    if using_saved {
        noko_plugin_youtube_core::auth::ensure_readonly(&store)
            .unwrap_or_else(|message| fail(message));
    }
    let cache = noko_plugin_youtube_core::refresh::TokenCache::default();
    let transport = noko_oauth::HttpxOAuthTransport::new();
    let token = noko_plugin_youtube_core::auth::access_token_with_refresh(
        noko_plugin_youtube_core::auth::TokenResolver {
            cache: &cache,
            store: &store,
            readonly_only: true,
            transport: &transport,
            client_id: env
                .get("YOUTUBE_GATEWAY_CLIENT_ID")
                .map_or("", String::as_str),
            client_secret: env
                .get("YOUTUBE_GATEWAY_CLIENT_SECRET")
                .map_or("", String::as_str),
        },
        env.get("YOUTUBE_GATEWAY_ACCESS_TOKEN").map(String::as_str),
        env.get("YOUTUBE_GATEWAY_TOKEN_STORE_JSON")
            .map(String::as_str),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap_or_else(|message| fail(message));
    if using_saved {
        noko_plugin_youtube_core::auth::ensure_readonly(&store)
            .unwrap_or_else(|message| fail(message));
    }
    token
}

fn usage_fail(message: &str) -> ! {
    eprintln!("{message}");
    std::process::exit(2)
}

fn scrub_output(body: &str, token: &str) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(token);
    redactor.scrub_json_response(body)
}

fn print_scrubbed(body: &str, token: &str) {
    match scrub_output(body, token) {
        Ok(output) => println!("{output}"),
        // Suppress provider data when redaction fails.
        Err(_) => std::process::exit(2),
    }
}

fn fail(message: &str) -> ! {
    let line = noko_plugin_youtube_core::models::error_line(
        noko_plugin_youtube_core::models::ErrorKind::Provider,
        message,
    )
    .unwrap_or_else(|_| "{\"kind\":\"provider\",\"message\":\"error\"}".to_owned());
    eprintln!("{line}");
    std::process::exit(1)
}

async fn auth(args: &[String]) {
    use noko_plugin_youtube_core::{
        YouTubeScope,
        auth::{AuthOptions, dispatch},
        store::{TokenStore, auth_directory},
    };
    use std::path::Path;
    struct Progress;
    impl noko_tool_kit::ProgressWriter for Progress {
        fn write_progress(&self, message: &str) {
            eprint!("{message}");
        }
    }
    let env: noko_tool_kit::EnvMap = std::env::vars().collect();
    let home = env
        .get("HOME")
        .map(Path::new)
        .unwrap_or_else(|| Path::new("."));
    let directory = auth_directory(
        env.get("NOKO_YOUTUBE_AUTH_DIR")
            .filter(|s| !s.is_empty())
            .map(Path::new),
        env.get("YOUTUBE_GATEWAY_AUTH_DIR")
            .filter(|s| !s.is_empty())
            .map(Path::new),
        home,
    );
    let store = TokenStore::new(directory);
    let browser = noko_oauth::PlatformBrowserOpener {
        spawner: noko_oauth::TokioProcessSpawner,
        clock: Box::new(noko_clock::SystemClock),
    };
    let transport = noko_oauth::HttpxOAuthTransport::new();
    let mut progress = Progress;
    let mut scope = YouTubeScope::Readonly;
    let mut no_open = false;
    let mut timeout = 120.0;
    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "--no-open" => no_open = true,
            "--scope" => {
                i += 1;
                scope = match args.get(i).map(String::as_str) {
                    Some("readonly") => YouTubeScope::Readonly,
                    _ => usage_fail("reader only permits readonly scope"),
                };
            }
            "--timeout" => {
                i += 1;
                timeout = args
                    .get(i)
                    .and_then(|value| noko_plugin_youtube_core::parse_timeout(value).ok())
                    .unwrap_or_else(|| fail("invalid timeout"));
            }
            _ => fail("invalid authentication option"),
        }
        i += 1;
    }
    if args[1] == "refresh" {
        noko_plugin_youtube_core::auth::ensure_readonly(&store)
            .unwrap_or_else(|message| fail(message));
    }
    let result = dispatch(
        &args[1],
        AuthOptions {
            store: &store,
            readonly_only: true,
            client_id: env
                .get("YOUTUBE_GATEWAY_CLIENT_ID")
                .map_or("", String::as_str),
            client_secret: env
                .get("YOUTUBE_GATEWAY_CLIENT_SECRET")
                .map_or("", String::as_str),
            browser: &browser,
            transport: &transport,
            clock: &noko_clock::SystemClock,
            env: &env,
            progress: &mut progress,
            scope,
            no_open,
            timeout: std::time::Duration::from_secs_f64(timeout),
        },
        tokio_util::sync::CancellationToken::new(),
    )
    .await;
    match result {
        Ok(message) => println!("{message}"),
        Err(message) => fail(message),
    }
}

#[cfg(test)]
mod output_redaction_tests {
    #[test]
    fn provider_data_and_keys_cannot_echo_token() {
        let input = r#"{"a\/b": "before a\u002fb after"}"#;
        let output = super::scrub_output(input, "a/b").expect("safe response");
        let value: serde_json::Value = serde_json::from_str(&output).expect("valid JSON");
        assert!(!value.to_string().contains("a/b"));
        assert!(super::scrub_output(r#"{"value":"REDACTED"}"#, "REDACTED").is_err());
    }
}
