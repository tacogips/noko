#![forbid(unsafe_code)]

pub mod auth;

use noko_google_auth::product::{GoogleProduct, GoogleRole, MarketingSubProduct, scopes_for};
use noko_plugin_gmarketing_core::{MarketingMode, Product};

/// Resolve the OAuth scopes allowed for a binary and marketing product.
#[must_use]
pub fn product_scopes(mode: MarketingMode, product: Product) -> Option<Vec<String>> {
    let role = match mode {
        MarketingMode::Reader => GoogleRole::Reader,
        MarketingMode::Writer => GoogleRole::Writer,
        MarketingMode::Deleter => GoogleRole::Deleter,
        MarketingMode::Admin => GoogleRole::Admin,
    };
    let product = match product {
        Product::GoogleAds => MarketingSubProduct::GoogleAds,
        Product::AdSense => MarketingSubProduct::AdSense,
        Product::AdMob => MarketingSubProduct::AdMob,
        Product::AnalyticsData => MarketingSubProduct::AnalyticsData,
        Product::SearchConsole => MarketingSubProduct::SearchConsole,
    };
    scopes_for(GoogleProduct::Marketing, role, Some(product))
}

/// Parse a marketing product selector.
#[must_use]
pub fn parse_product(value: &str) -> Option<Product> {
    match value {
        "google-ads" => Some(Product::GoogleAds),
        "adsense" => Some(Product::AdSense),
        "admob" => Some(Product::AdMob),
        "analytics-data" => Some(Product::AnalyticsData),
        "search-console" => Some(Product::SearchConsole),
        _ => None,
    }
}

/// Parse valueless --no-browser and valued flags, rejecting duplicates.
pub fn parse_flags(
    args: &[String],
) -> Result<std::collections::BTreeMap<String, Option<String>>, String> {
    let mut flags = std::collections::BTreeMap::new();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if !arg.starts_with("--") {
            return Err("Expected a flag".into());
        }
        let (key, inline) = arg
            .split_once('=')
            .map_or((arg.as_str(), None), |(a, b)| (a, Some(b)));
        if key.len() <= 2 {
            return Err("Invalid flag".into());
        }
        let value = if key == "--no-browser" {
            if inline.is_some() {
                return Err("Flag does not take a value".into());
            }
            None
        } else if let Some(value) = inline {
            Some(value.to_owned())
        } else {
            i += 1;
            Some(
                args.get(i)
                    .filter(|v| !v.starts_with("--"))
                    .ok_or("Flag requires a value")?
                    .clone(),
            )
        };
        if value
            .as_deref()
            .is_some_and(|v| v.is_empty() || v.starts_with("--"))
            || flags.insert(key.to_owned(), value).is_some()
        {
            return Err("Invalid or duplicate flag".into());
        }
        i += 1;
    }
    Ok(flags)
}

/// Tier-specific command implementation.
pub trait TierHandler {
    fn handle<'a>(
        &'a self,
        args: &'a [String],
        env: &'a noko_tool_kit::EnvMap,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, String>> + 'a>>;
}

/// Parse and validate a mutation phase.
pub fn parse_action(value: &str) -> Result<noko_plugin_gmarketing_core::Action, String> {
    match value {
        "plan" => Ok(noko_plugin_gmarketing_core::Action::Plan),
        "validate" => Ok(noko_plugin_gmarketing_core::Action::Validate),
        "apply" => Ok(noko_plugin_gmarketing_core::Action::Apply),
        _ => Err("Invalid action".into()),
    }
}

/// Reject flags outside the command's documented set.
pub fn check_allowed(
    flags: &std::collections::BTreeMap<String, Option<String>>,
    allowed: &[&str],
) -> Result<(), String> {
    if flags.keys().any(|key| !allowed.contains(&key.as_str())) {
        return Err("Unknown flag".into());
    }
    Ok(())
}

/// Get a required valued flag.
pub fn required<'a>(
    flags: &'a std::collections::BTreeMap<String, Option<String>>,
    name: &str,
) -> Result<&'a str, String> {
    flags
        .get(name)
        .and_then(Option::as_deref)
        .ok_or_else(|| format!("Missing {name}"))
}

/// Construct an Ads sender from an explicit environment snapshot.
#[must_use]
pub fn ads_transport(
    env: &noko_tool_kit::EnvMap,
) -> noko_plugin_gmarketing_core::ads::AdsHttpTransport {
    let access = env
        .get("NOKO_GOOGLE_MARKETING_ACCESS_TOKEN")
        .cloned()
        .unwrap_or_default();
    let developer = env
        .get("NOKO_GOOGLE_MARKETING_DEVELOPER_TOKEN")
        .cloned()
        .unwrap_or_default();
    noko_plugin_gmarketing_core::ads::AdsHttpTransport::new(
        noko_google_auth::SecretString::new(access),
        noko_google_auth::SecretString::new(developer),
        tokio_util::sync::CancellationToken::new(),
    )
}

/// Run the currently available common command surface.
pub fn run(args: &[String], _mode: MarketingMode) -> Result<String, String> {
    match args {
        [arg] if arg == "--version" => Ok(format!(
            "noko-google-marketing {}",
            env!("CARGO_PKG_VERSION")
        )),
        [] => Ok("Google Marketing: use --help for usage".to_owned()),
        [arg] if arg == "catalog" => {
            serde_json::to_string(&noko_plugin_gmarketing_core::catalog::catalog())
                .map_err(|_| "Unable to build catalog".to_owned())
        }
        [arg] if arg == "--help" => Ok("Google Marketing
Usage: --help | --version"
            .to_owned()),
        _ => Err("Command is not implemented".to_owned()),
    }
}

fn configured_environment(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
) -> Result<noko_tool_kit::EnvMap, String> {
    let mut result = env.clone();
    if args.is_empty()
        || matches!(
            args.first().map(String::as_str),
            Some("--help" | "--version" | "catalog")
        )
    {
        return Ok(result);
    }
    let Some(path) = env.get("NOKO_GOOGLE_MARKETING_CONFIG_PATH") else {
        return Ok(result);
    };
    let path = std::path::Path::new(path);
    let metadata = std::fs::metadata(path).map_err(|_| "Unable to read profile configuration")?;
    if metadata.len() > 1_048_576 {
        return Err("Profile configuration is too large".into());
    }
    let contents =
        std::fs::read_to_string(path).map_err(|_| "Unable to read profile configuration")?;
    let profiles = noko_plugin_gmarketing_core::config::parse_profiles(&contents, path)
        .map_err(|_| "Invalid profile configuration")?;
    let flags_start = if args.first().is_some_and(|v| v == "auth") {
        2
    } else {
        args.iter()
            .position(|v| v.starts_with("--"))
            .unwrap_or(args.len())
    };
    let flags = parse_flags(&args[flags_start.min(args.len())..])?;
    let product = flags
        .get("--product")
        .and_then(Option::as_deref)
        .unwrap_or_else(|| match args.first().map(String::as_str) {
            Some("admob") => "admob",
            Some("adsense") => "adsense",
            Some("analytics-data") => "analytics-data",
            Some("search-console") => "search-console",
            _ => "google-ads",
        });
    let selected = flags.get("--profile").and_then(Option::as_deref);
    let mut matches = profiles.into_iter().filter(|p| {
        p.product.as_str() == product && selected.is_none_or(|id| p.id.eq_ignore_ascii_case(id))
    });
    let profile = matches.next().ok_or("Profile not found")?;
    if matches.next().is_some() {
        return Err("Select one profile".into());
    }
    let token_path = if profile.token_path.is_absolute() {
        profile.token_path
    } else {
        path.parent()
            .ok_or("Invalid configuration path")?
            .join(profile.token_path)
    };
    result.insert(
        "NOKO_GOOGLE_MARKETING_CONFIG_TOKEN_PATH".to_owned(),
        token_path.to_str().ok_or("Invalid token path")?.to_owned(),
    );
    if !result.contains_key("NOKO_GOOGLE_MARKETING_ACCESS_TOKEN")
        && !result.contains_key("NOKO_GOOGLE_MARKETING_TOKEN_STORE_JSON")
        && !result.contains_key("NOKO_GOOGLE_MARKETING_TOKEN_STORE_PATH")
    {
        result.insert(
            "NOKO_GOOGLE_MARKETING_TOKEN_STORE_PATH".to_owned(),
            token_path.to_str().ok_or("Invalid token path")?.to_owned(),
        );
    }
    if let Some(developer_token) = profile.developer_token {
        result
            .entry("NOKO_GOOGLE_MARKETING_DEVELOPER_TOKEN".to_owned())
            .or_insert(developer_token);
    }
    Ok(result)
}

fn scrub_provider_output(
    output: &str,
    env: &noko_tool_kit::EnvMap,
) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for name in [
        "NOKO_GOOGLE_MARKETING_ACCESS_TOKEN",
        "NOKO_GOOGLE_MARKETING_DEVELOPER_TOKEN",
    ] {
        if let Some(secret) = env.get(name) {
            redactor.register_exact_secret(secret);
        }
    }
    if serde_json::from_str::<serde_json::Value>(output).is_ok() {
        redactor.scrub_json_response(output)
    } else {
        redactor.scrub_response(output)
    }
}

async fn handle_safely(
    handler: &dyn TierHandler,
    args: &[String],
    env: &noko_tool_kit::EnvMap,
) -> Result<String, String> {
    let result = handler.handle(args, env).await;
    match result {
        Ok(output) => {
            scrub_provider_output(&output, env).map_err(|_| "Response redaction failed".to_owned())
        }
        Err(error) => Err(scrub_provider_output(&error, env)
            .unwrap_or_else(|_| "Response redaction failed".to_owned())),
    }
}

/// Run common commands with an explicit environment and tier handler.
/// Responses that cannot be safely redacted are suppressed with exit code 2.
pub async fn run_with_env(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
    mode: MarketingMode,
    handler: &dyn TierHandler,
) -> noko_tool_kit::RunResult {
    if let Err(error) = auth::validate_scope_configuration(env) {
        return noko_tool_kit::RunResult {
            stdout: vec![],
            stderr: format!("{error}\n").into_bytes(),
            exit_code: 2,
        };
    }
    let configured = match configured_environment(args, env) {
        Ok(value) => value,
        Err(error) => {
            return noko_tool_kit::RunResult {
                stdout: vec![],
                stderr: format!("{error}\n").into_bytes(),
                exit_code: 2,
            };
        }
    };
    let env = &configured;
    if args.first().is_some_and(|arg| arg == "auth") {
        if args.len() < 2 || !matches!(args[1].as_str(), "login" | "status" | "logout") {
            return noko_tool_kit::RunResult {
                stdout: vec![],
                stderr: b"Invalid authentication action\n".to_vec(),
                exit_code: 2,
            };
        }
        let flags = match parse_flags(&args[2..]) {
            Ok(flags) => flags,
            Err(error) => {
                return noko_tool_kit::RunResult {
                    stdout: vec![],
                    stderr: format!("{error}\n").into_bytes(),
                    exit_code: 2,
                };
            }
        };
        if let Err(error) = check_allowed(&flags, &["--product", "--profile", "--no-browser"]) {
            return noko_tool_kit::RunResult {
                stdout: vec![],
                stderr: format!("{error}\n").into_bytes(),
                exit_code: 2,
            };
        }
        let product = flags
            .get("--product")
            .and_then(Option::as_deref)
            .unwrap_or("google-ads");
        let Some(product) = parse_product(product) else {
            return noko_tool_kit::RunResult {
                stdout: vec![],
                stderr: b"Unknown marketing product\n".to_vec(),
                exit_code: 2,
            };
        };
        if product_scopes(mode, product).is_none() {
            return noko_tool_kit::RunResult {
                stdout: vec![],
                stderr: b"Product is unavailable in this tier\n".to_vec(),
                exit_code: 2,
            };
        }
        return auth::run(args, env, mode).await;
    }
    let output = match run(args, mode) {
        Ok(output) => Ok(output),
        Err(_) => {
            let initial = handle_safely(handler, args, env).await;
            if !env.contains_key("NOKO_GOOGLE_MARKETING_ACCESS_TOKEN")
                && initial.as_ref().err().is_some_and(|error| {
                    matches!(
                        error.as_str(),
                        "Authentication required" | "invalid Google Ads request"
                    )
                })
            {
                let product = match args.first().map(String::as_str) {
                    Some("admob") => "admob",
                    Some("adsense") => "adsense",
                    Some("analytics-data") => "analytics-data",
                    Some("search-console") => "search-console",
                    _ => "google-ads",
                };
                match auth::access_token(env, mode, product, None).await {
                    Ok(token) => {
                        let mut resolved = env.clone();
                        resolved.insert(
                            "NOKO_GOOGLE_MARKETING_ACCESS_TOKEN".to_owned(),
                            token.expose_secret().to_owned(),
                        );
                        handle_safely(handler, args, &resolved).await
                    }
                    Err(_) => initial,
                }
            } else {
                initial
            }
        }
    };
    match output {
        Ok(output) => noko_tool_kit::RunResult {
            stdout: format!("{output}\n").into_bytes(),
            stderr: vec![],
            exit_code: 0,
        },
        Err(error) => noko_tool_kit::RunResult {
            stdout: vec![],
            stderr: format!("{error}\n").into_bytes(),
            exit_code: 2,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    proptest::proptest! {
        #[test]
        fn generated_provider_output_overlap_repetition_and_scalars(part in "[qxyz]{2,8}") {
            let secret = format!("q{part}q");
            let overlap = secret[1..].to_owned();
            let env = noko_tool_kit::EnvMap::from([
                ("NOKO_GOOGLE_MARKETING_ACCESS_TOKEN".into(), secret.clone()),
                ("NOKO_GOOGLE_MARKETING_DEVELOPER_TOKEN".into(), overlap.clone()),
            ]);
            let input = serde_json::json!({"value": format!("prefix:{secret}{secret}{overlap}:suffix")}).to_string();
            let output = scrub_provider_output(&input, &env).expect("safe response");
            proptest::prop_assert!(!output.contains(&secret));
            proptest::prop_assert!(!output.contains(&overlap));
            for scalar in ["null", "0", "1"] {
                let env = noko_tool_kit::EnvMap::from([("NOKO_GOOGLE_MARKETING_ACCESS_TOKEN".into(), scalar.into())]);
                let input = serde_json::json!({"value": format!("prefix:{scalar}{scalar}:suffix")}).to_string();
                let output = scrub_provider_output(&input, &env).expect("safe scalar string");
                proptest::prop_assert!(!output.contains(scalar));
            }
            let env = noko_tool_kit::EnvMap::from([("NOKO_GOOGLE_MARKETING_ACCESS_TOKEN".into(), "REDACTED".into())]);
            let failure = scrub_provider_output(r#"{"value":"REDACTED"}"#, &env);
            proptest::prop_assert!(failure.is_err());
        }
    }
    #[test]
    fn provider_responses_scrub_both_tokens_and_fail_closed() {
        let env = noko_tool_kit::EnvMap::from([
            (
                "NOKO_GOOGLE_MARKETING_ACCESS_TOKEN".into(),
                "access-secret".into(),
            ),
            (
                "NOKO_GOOGLE_MARKETING_DEVELOPER_TOKEN".into(),
                "dev-secret".into(),
            ),
        ]);
        let output = scrub_provider_output(
            r#"{"access-secret":"before dev-secretdev-secret after"}"#,
            &env,
        )
        .unwrap();
        assert!(!output.contains("access-secret"));
        assert!(!output.contains("dev-secret"));
        let env = noko_tool_kit::EnvMap::from([(
            "NOKO_GOOGLE_MARKETING_ACCESS_TOKEN".into(),
            "null".into(),
        )]);
        assert_eq!(
            scrub_provider_output(r#"{"value":null}"#, &env),
            Err(noko_redact::RedactionFailure)
        );
    }

    #[tokio::test]
    async fn mocked_handler_echo_is_scrubbed_before_stdout() {
        struct Echo;
        impl TierHandler for Echo {
            fn handle<'a>(
                &'a self,
                _: &'a [String],
                _: &'a noko_tool_kit::EnvMap,
            ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, String>> + 'a>>
            {
                Box::pin(async { Ok(r#"{"value":"access-secret dev-secret"}"#.into()) })
            }
        }
        let env = noko_tool_kit::EnvMap::from([
            (
                "NOKO_GOOGLE_MARKETING_ACCESS_TOKEN".into(),
                "access-secret".into(),
            ),
            (
                "NOKO_GOOGLE_MARKETING_DEVELOPER_TOKEN".into(),
                "dev-secret".into(),
            ),
        ]);
        let args = ["google-ads", "accessible-customers"].map(str::to_owned);
        let output = run_with_env(&args, &env, MarketingMode::Reader, &Echo).await;
        assert_eq!(output.exit_code, 0);
        let stdout = String::from_utf8(output.stdout).unwrap();
        assert!(!stdout.contains("access-secret"));
        assert!(!stdout.contains("dev-secret"));
    }

    #[test]
    fn strict_flags_reject_missing_values_and_duplicates() {
        assert!(parse_flags(&["--no-browser".into()]).is_ok());
        assert!(parse_flags(&["--no-browser=true".into()]).is_err());
        assert!(parse_flags(&["--product".into()]).is_err());
        assert!(parse_flags(&["--product".into(), "--other".into()]).is_err());
        assert!(parse_flags(&["--product=--other".into()]).is_err());
        assert!(parse_flags(&["--product=a".into(), "--product=b".into()]).is_err());
    }
    struct NoHandler;
    impl TierHandler for NoHandler {
        fn handle<'a>(
            &'a self,
            _: &'a [String],
            _: &'a noko_tool_kit::EnvMap,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, String>> + 'a>>
        {
            Box::pin(async { Err("unsupported".into()) })
        }
    }
    #[tokio::test]
    async fn rejects_unsupported_product_before_bootstrap() {
        let args = [
            "auth".into(),
            "login".into(),
            "--product".into(),
            "adsense".into(),
        ];
        let result = run_with_env(
            &args,
            &noko_tool_kit::EnvMap::new(),
            MarketingMode::Writer,
            &NoHandler,
        )
        .await;
        assert_eq!(result.exit_code, 2);
    }
    #[test]
    fn role_matrix_is_enforced() {
        assert!(product_scopes(MarketingMode::Writer, Product::AdSense).is_none());
        assert!(product_scopes(MarketingMode::Admin, Product::AdMob).is_none());
        assert!(product_scopes(MarketingMode::Reader, Product::AdSense).is_some());
    }

    #[tokio::test]
    async fn invalid_config_is_rejected_before_tier_execution() {
        use std::cell::Cell;
        struct Counting(Cell<usize>);
        impl TierHandler for Counting {
            fn handle<'a>(
                &'a self,
                _: &'a [String],
                _: &'a noko_tool_kit::EnvMap,
            ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<String, String>> + 'a>>
            {
                Box::pin(async move {
                    self.0.set(self.0.get() + 1);
                    Ok("executed".into())
                })
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.toml");
        std::fs::write(
            &path,
            "[[profiles]]\nid='x'\nproduct='google-ads'\ntoken_path='token'\n",
        )
        .unwrap();
        let env = noko_tool_kit::EnvMap::from([(
            "NOKO_GOOGLE_MARKETING_CONFIG_PATH".into(),
            path.to_str().unwrap().into(),
        )]);
        let handler = Counting(Cell::new(0));
        let args = ["google-ads", "accessible-customers"].map(str::to_owned);
        let result = run_with_env(&args, &env, MarketingMode::Reader, &handler).await;
        assert_eq!(result.exit_code, 2);
        assert_eq!(handler.0.get(), 0);
    }
}
