#![forbid(unsafe_code)]

mod write;

#[tokio::main]
async fn main() {
    #[cfg(feature = "mock-provider")]
    if let Ok(origin) = std::env::var("NOKO_YOUTUBE_MOCK_ORIGIN") {
        noko_plugin_youtube_write::set_mock_origin(origin);
    }
    let args: Vec<String> = std::env::args().skip(1).collect();
    match noko_plugin_youtube_cli::parse_command(&args) {
        Ok(noko_plugin_youtube_cli::Command::Help) => println!(
            "Usage: noko-youtube <list|videos|channels|playlist-items|captions|collect|video-upload|video-privacy|caption-upload|insert|delete|auth>\n\nWrite commands resolve tokens from direct input or saved credentials, refreshing when needed, and require an explicit --scope force-ssl declaration:\n  insert --scope force-ssl --expected-channel ID --channel-id ID\n  delete --scope force-ssl --expected-channel ID --subscription-id ID\n  video-privacy --scope force-ssl --expected-channel ID --video-id ID --privacy private|public|unlisted\n  caption-upload --scope force-ssl --expected-channel ID --video-id ID --name NAME --language CODE --media-type TYPE --file PATH\n  video-upload --scope force-ssl --expected-channel ID --title TITLE --media-type TYPE --file PATH [--description TEXT]"
        ),
        Ok(noko_plugin_youtube_cli::Command::Version) => {
            println!("noko-youtube {}", env!("CARGO_PKG_VERSION"))
        }
        Ok(noko_plugin_youtube_cli::Command::Read) => read(&args).await,
        Ok(noko_plugin_youtube_cli::Command::Write) => {
            write::validate_args(&args).unwrap_or_else(|message| usage_fail(message));
            let env: noko_tool_kit::EnvMap = std::env::vars().collect();
            let token = resolve_token(&env)
                .await
                .unwrap_or_else(|message| auth_fail(message));
            let result = write::dispatch(
                &args,
                &token,
                &noko_plugin_youtube_core::YouTubeTransport::default(),
                &tokio_util::sync::CancellationToken::new(),
            )
            .await;
            match result {
                Ok(body) if body.is_empty() => {}
                Ok(body) => print_scrubbed(&body, &token),
                Err(message) => fail(message),
            }
        }
        Ok(noko_plugin_youtube_cli::Command::Auth) => auth(&args).await,
        Ok(noko_plugin_youtube_cli::Command::Collect) => fail("collect is available in the reader"),
        Err(message) => usage_fail(message),
    }
}

async fn read(args: &[String]) {
    let (resource, query) = noko_plugin_youtube_read::parse_read_args(args)
        .unwrap_or_else(|_| usage_fail("invalid read options"));
    let env: std::collections::BTreeMap<String, String> = std::env::vars().collect();
    let token = resolve_token(&env)
        .await
        .unwrap_or_else(|message| fail(message));
    let pairs: Vec<(&str, &str)> = query
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let transport = noko_plugin_youtube_core::YouTubeTransport::default();
    let cancel = tokio_util::sync::CancellationToken::new();
    #[cfg(feature = "mock-provider")]
    let response = if let Ok(origin) = std::env::var("NOKO_YOUTUBE_MOCK_ORIGIN") {
        noko_plugin_youtube_read::get_resource_mock(
            &transport, &origin, resource, &token, &pairs, &cancel,
        )
        .await
    } else {
        noko_plugin_youtube_read::get_resource(&transport, resource, &token, &pairs, &cancel).await
    };
    #[cfg(not(feature = "mock-provider"))]
    let response =
        noko_plugin_youtube_read::get_resource(&transport, resource, &token, &pairs, &cancel).await;
    let (status, body) = response.unwrap_or_else(|error| {
        #[cfg(feature = "mock-provider")]
        if matches!(
            error,
            noko_plugin_youtube_read::ReadError::InvalidMockOrigin
        ) {
            fail("invalid mock provider origin");
        }
        let _ = error;
        fail("read request failed")
    });
    if !status.is_success() {
        fail("provider rejected read request");
    }
    let text = String::from_utf8(body).unwrap_or_else(|_| fail("provider returned invalid UTF-8"));
    print_scrubbed(&text, &token);
}

fn auth_fail(message: &str) -> ! {
    let line = noko_plugin_youtube_core::models::error_line(
        noko_plugin_youtube_core::models::ErrorKind::Authentication,
        message,
    )
    .unwrap_or_else(|_| "authentication required".to_owned());
    eprintln!("{line}");
    std::process::exit(4)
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

fn usage_fail(message: &str) -> ! {
    let line = noko_plugin_youtube_core::models::error_line(
        noko_plugin_youtube_core::models::ErrorKind::InvalidArgument,
        message,
    )
    .unwrap_or_else(|_| "invalid arguments".to_owned());
    eprintln!("{line}");
    std::process::exit(2)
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
                    Some("force-ssl") => YouTubeScope::ForceSsl,
                    _ => fail("invalid scope"),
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
    let result = dispatch(
        &args[1],
        AuthOptions {
            store: &store,
            readonly_only: false,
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

async fn resolve_token(env: &noko_tool_kit::EnvMap) -> Result<String, &'static str> {
    use std::path::Path;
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
    let cache = noko_plugin_youtube_core::refresh::TokenCache::default();
    let transport = noko_oauth::HttpxOAuthTransport::new();
    noko_plugin_youtube_core::auth::access_token_with_refresh(
        noko_plugin_youtube_core::auth::TokenResolver {
            cache: &cache,
            store: &store,
            readonly_only: false,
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
