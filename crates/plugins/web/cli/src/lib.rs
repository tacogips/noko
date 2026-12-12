#![forbid(unsafe_code)]

mod bounded_io;
mod config_output;
pub use config_output::scrub_output;
mod learn_feed_fallback;
mod learn_validate;
pub mod llm;
mod llm_config;
mod rest_cli;
mod strategy_extract;
pub use rest_cli::{RestError, rest, rest_with_context};

pub use noko_plugin_web_core::ssrf::ExecContext as ExecutionContext;

/// Result of parsing the standalone command line.
#[derive(Debug, PartialEq, Eq)]
pub enum Command {
    Help,
    Version,
    Unsupported,
}

/// Parse help and version flags without reading process environment.
#[must_use]
pub fn parse_args(args: &[String]) -> Command {
    match args.first().map(String::as_str) {
        None | Some("--help" | "-h" | "help") => Command::Help,
        Some("--version" | "-V") => Command::Version,
        Some(_) => Command::Unsupported,
    }
}

/// Describe the supported command surface.
pub const HELP: &str = "Usage: noko-web <config|fetch|rest|strategy|collect> [options]\n";

fn prepare_store(path: &std::path::Path) -> Result<(), String> {
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty())
        && !parent.exists()
    {
        #[cfg(target_os = "macos")]
        let options = noko_fsafe::PrivateDirOptions {
            allow_root_owned_symlinks: vec!["/tmp".into(), "/var".into()],
        };
        #[cfg(not(target_os = "macos"))]
        let options = noko_fsafe::PrivateDirOptions::default();
        noko_fsafe::ensure_private_dir(parent, &options).map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// Initialize or display configuration using an explicitly supplied environment.
pub fn config(
    args: &[String],
    env: &std::collections::BTreeMap<String, String>,
) -> Result<serde_json::Value, String> {
    let operation = args
        .first()
        .map(String::as_str)
        .ok_or("config requires an operation")?;
    let mut path = None;
    let mut force = false;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--force" if operation == "init" => {
                force = true;
                i += 1;
            }
            "--path" | "--config" => {
                let value = args
                    .get(i + 1)
                    .filter(|v| !v.starts_with("--"))
                    .ok_or("missing config path")?;
                if path.replace(std::path::PathBuf::from(value)).is_some() {
                    return Err("config path specified more than once".into());
                }
                i += 2;
            }
            _ => return Err("invalid config option".into()),
        }
    }
    let path = noko_plugin_web_core::config::resolve_path(path.as_deref(), env)
        .map_err(|e| e.to_string())?;
    match operation {
        "init" => {
            noko_plugin_web_core::config::init(&path, force).map_err(|e| e.to_string())?;
            Ok(serde_json::json!({"path": path}))
        }
        "show" => {
            let value = noko_plugin_web_core::config::load(&path).map_err(|e| e.to_string())?;
            config_output::scrub(&value, env).map_err(|e| e.to_string())
        }
        _ => Err("invalid config operation".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn config_rejects_flag_shaped_path() {
        let args = ["init", "--path", "--force"].map(str::to_owned);
        assert_eq!(
            config(&args, &Default::default()).unwrap_err(),
            "missing config path"
        );
    }

    #[tokio::test]
    async fn learning_rejects_flag_shaped_option_values() {
        for option in ["--hints", "--schema-file", "--count"] {
            let args = ["https://example.test", option, "--other"].map(str::to_owned);
            let result =
                learn_feed_with_env(&args, std::path::Path::new("unused"), &Default::default())
                    .await;
            assert_eq!(result.unwrap_err(), "missing learning option value");
        }
    }
    #[test]
    fn recognizes_help_and_version() {
        assert_eq!(parse_args(&[]), Command::Help);
        assert_eq!(parse_args(&["--version".into()]), Command::Version);
        assert_eq!(parse_args(&["unknown".into()]), Command::Unsupported);
    }

    #[test]
    fn config_init_show_and_refuse_overwrite() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("config/settings.json");
        let env = std::collections::BTreeMap::new();
        let path = path.to_string_lossy().into_owned();
        let args = vec!["init".into(), "--path".into(), path.clone()];
        config(&args, &env).unwrap();
        assert!(config(&args, &env).is_err());
        let show = vec!["show".into(), "--path".into(), path];
        assert_eq!(config(&show, &env).unwrap(), serde_json::json!({}));
    }
}

/// Execute a strategy operation against an explicit database path.
pub fn strategy(args: &[String], path: &std::path::Path) -> Result<serde_json::Value, String> {
    let Some(operation) = args.first().map(String::as_str) else {
        return Err("strategy requires an operation".into());
    };
    prepare_store(path)?;
    let mut store = noko_plugin_web_store::StrategyStore::open(path).map_err(|e| e.to_string())?;
    match (operation, &args[1..]) {
        ("list", rest) if rest.is_empty() || rest == ["--json"] => {
            let names = store.list().map_err(|e| e.to_string())?;
            let mut records = Vec::with_capacity(names.len());
            for name in names {
                let record = store
                    .get(&name)
                    .map_err(|e| e.to_string())?
                    .ok_or_else(|| "strategy disappeared".to_owned())?;
                records.push(
                    serde_json::json!({"name":record.name,"version":record.version,
                    "rules":record.rules,"successes":record.successes,"failures":record.failures}),
                );
            }
            Ok(serde_json::json!(records))
        }
        ("show", [name, rest @ ..]) if rest.is_empty() || rest == ["--json"] => {
            let record = store
                .get(name)
                .map_err(|e| e.to_string())?
                .ok_or_else(|| "strategy not found".to_owned())?;
            Ok(
                serde_json::json!({"name": record.name, "version": record.version,
                "rules": record.rules, "successes": record.successes, "failures": record.failures}),
            )
        }
        ("update", [name, rules]) => {
            let version = store.save(name, rules).map_err(|e| e.to_string())?;
            Ok(serde_json::json!({"name": name, "version": version}))
        }
        ("delete", [name]) => {
            let deleted = store.delete(name).map_err(|e| e.to_string())?;
            if !deleted {
                return Err("strategy not found".into());
            }
            Ok(serde_json::json!({"name": name, "deleted": deleted}))
        }
        _ => Err("invalid strategy operation or arguments".into()),
    }
}

/// Discover, validate, and persist an RSS or Atom strategy for a source.
pub async fn learn_feed(
    args: &[String],
    path: &std::path::Path,
) -> Result<serde_json::Value, String> {
    learn_feed_with_env(args, path, &Default::default()).await
}

/// Learn a strategy with configuration and secrets supplied by the caller.
pub async fn learn_feed_with_env(
    args: &[String],
    path: &std::path::Path,
    env: &std::collections::BTreeMap<String, String>,
) -> Result<serde_json::Value, String> {
    learn_feed_with_fetch(args, path, env, |url| async move {
        noko_plugin_web_scrape::fetch_with_final_url(url, http::HeaderMap::new(), 8 * 1024 * 1024)
            .await
    })
    .await
}

async fn learn_feed_with_fetch(
    args: &[String],
    path: &std::path::Path,
    env: &std::collections::BTreeMap<String, String>,
    fetch: impl AsyncFn(
        url::Url,
    ) -> Result<
        (http::Response<Vec<u8>>, url::Url),
        Box<dyn std::error::Error + Send + Sync>,
    > + Copy,
) -> Result<serde_json::Value, String> {
    let (args, config, _) = llm_config::options(args, env)?;
    let source = args.first().ok_or("strategy learn requires a URL")?;
    let mut limit = 20_usize;
    let mut hints = None;
    let mut schema = None;
    let mut index = 1;
    while index < args.len() {
        let value = args
            .get(index + 1)
            .filter(|v| !v.starts_with("--"))
            .ok_or("missing learning option value")?;
        match args[index].as_str() {
            "--count" => {
                limit = value.parse().map_err(|_| "invalid count")?;
                if !(1..=1000).contains(&limit) {
                    return Err("invalid count".into());
                }
            }
            "--hints" if value.len() <= 65536 => hints = Some(value.clone()),
            "--schema-file" => {
                let bytes =
                    bounded_io::read_file(value, 1024 * 1024).map_err(|_| "cannot read schema")?;
                schema = Some(
                    serde_json::from_slice::<serde_json::Value>(&bytes)
                        .map_err(|_| "invalid schema")?,
                );
            }
            _ => return Err("invalid learning option".into()),
        }
        index += 2;
    }
    let url = url::Url::parse(source).map_err(|_| "invalid source URL")?;
    let (response, final_url) = fetch(url).await.map_err(|_| "source fetch failed")?;
    if !response.status().is_success() {
        return Err("source fetch failed".into());
    }
    let text = std::str::from_utf8(response.body()).map_err(|_| "invalid source encoding")?;
    let adapter = llm::LlmAdapter::from_config(&config, env)?;
    let discovery = learn_feed_fallback::learn_feed_with_fetch(
        source,
        path,
        limit,
        hints.clone(),
        schema.clone(),
        text,
        final_url.clone(),
        fetch,
    )
    .await;
    match discovery {
        Ok(result) => return Ok(result),
        Err(error)
            if adapter.is_some() && (error == "no valid feed found" || error == "invalid feed") => {
        }
        Err(error) => return Err(error),
    }
    let adapter = adapter.ok_or("LLM is not configured")?;
    struct Provider<'a>(&'a llm::LlmAdapter, &'a str);
    impl noko_plugin_web_learn::ProposalProvider for Provider<'_> {
        fn propose(&self, prompt: &str) -> Result<serde_json::Value, String> {
            let mut value = self
                .0
                .complete_json(prompt)
                .map_err(|error| error.to_string())?;
            let object = value.as_object_mut().ok_or("invalid strategy proposal")?;
            object.insert("source_url".into(), self.1.into());
            for key in ["feed_url", "url"] {
                if let Some(target) = object.get(key).and_then(serde_json::Value::as_str) {
                    let base = url::Url::parse(self.1).map_err(|_| "invalid source URL")?;
                    let resolved = base.join(target).map_err(|_| "invalid strategy URL")?;
                    object.insert(key.into(), resolved.as_str().into());
                }
            }
            Ok(value)
        }
    }
    let discovered = learn_feed_fallback::feed_prompt_candidates(&final_url, text)?;
    let sitemap = learn_feed_fallback::sitemap_prompt_with_fetch(&final_url, fetch).await;
    let prompt = format!(
        "Propose a JSON strategy for extracting items from {source}. Prefer feed, then json, css, and llm. Discovered feeds: {discovered}. Sitemap: {sitemap}. Return an object with kind (feed, json, css, or llm), source_url and the necessary feed_url, path, or selector. Hints: {}. Required schema: {}. Content: {}",
        hints.as_deref().unwrap_or(""),
        schema
            .as_ref()
            .map_or_else(|| "null".to_owned(), ToString::to_string),
        text.chars().take(60_000).collect::<String>()
    );
    let source_owned = source.to_owned();
    let text_owned = text.to_owned();
    let (rules, sample_count) = tokio::task::spawn_blocking(move || {
        let source = source_owned.as_str();
        let text = text_owned.as_str();
        let mut accepted_items = Vec::new();
        let rules = noko_plugin_web_learn::learn_with_provider(
            &Provider(&adapter, source),
            &prompt,
            3,
            |proposal| {
                let kind = proposal
                    .get("kind")
                    .and_then(serde_json::Value::as_str)
                    .ok_or("missing strategy kind")?;
                if !matches!(kind, "feed" | "json" | "css" | "llm") {
                    return Err("unsupported strategy kind".into());
                }
                let items = learn_validate::sample(proposal, text, &final_url, limit, &adapter)?;
                if items.is_empty() {
                    return Err("strategy returned no items".into());
                }
                if let Some(schema) = &schema {
                    for item in &items {
                        noko_plugin_web_core::model::validate_schema(schema, item)
                            .map_err(|_| "sample does not match schema")?;
                    }
                }
                accepted_items = items;
                Ok(())
            },
        )
        .map_err(|e| e.to_string())?;
        Ok::<_, String>((rules, accepted_items.len()))
    })
    .await
    .map_err(|_| "strategy learning failed")??;
    prepare_store(path)?;
    let mut store = noko_plugin_web_store::StrategyStore::open(path).map_err(|e| e.to_string())?;
    let mut rules = rules;
    rules.sort_all_objects();
    let version = store
        .save(source, &rules.to_string())
        .map_err(|e| e.to_string())?;
    Ok(
        serde_json::json!({"name":source, "version":version, "strategy":rules, "sample_count":sample_count}),
    )
}

#[cfg(test)]
mod strategy_tests {
    #[cfg(unix)]
    #[tokio::test]
    async fn learned_rules_are_stored_in_feature_off_order() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("llm");
        std::fs::write(
            &script,
            "#!/bin/sh\nIFS= read -r prompt\ncase \"$prompt\" in\n  'Propose '*) printf '%s' '{\"z\":{\"z\":1,\"a\":2},\"kind\":\"llm\"}' ;;\n  *) printf '%s' '[{\"url\":\"https://example.test/article\",\"title\":\"News\"}]' ;;\nesac\n",
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let config = dir.path().join("config.json");
        std::fs::write(
            &config,
            serde_json::to_vec(&serde_json::json!({"llm":{"mode":"command", "command":[script]}}))
                .unwrap(),
        )
        .unwrap();
        let source = "https://example.test/";
        let args = vec![
            source.into(),
            "--config".into(),
            config.to_string_lossy().into_owned(),
        ];
        let path = dir.path().canonicalize().unwrap().join("strategies.db");
        let fetch =
            |url: url::Url| async move { Ok((http::Response::new(b"<p>news</p>".to_vec()), url)) };
        super::learn_feed_with_fetch(&args, &path, &Default::default(), fetch)
            .await
            .unwrap();
        let store = noko_plugin_web_store::StrategyStore::open(&path).unwrap();
        let rules = store.get(source).unwrap().unwrap().rules;
        assert_eq!(
            rules,
            r#"{"kind":"llm","source_url":"https://example.test/","z":{"a":2,"z":1}}"#
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn discovery_finishes_before_llm_receives_learning_request() {
        use noko_plugin_web_core::{ssrf::ExecContext, transport::send_standalone};
        use std::os::unix::fs::PermissionsExt;
        use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};

        let server = MockServer::start().await;
        for (route, body) in [
            (
                "/",
                "<link rel='alternate' type='application/rss+xml' href='/feed'><p>news</p>",
            ),
            ("/feed", "not a feed"),
            (
                "/sitemap.xml",
                "<urlset><url><loc>https://example.test/article</loc></url></urlset>",
            ),
        ] {
            Mock::given(path(route))
                .respond_with(ResponseTemplate::new(200).set_body_string(body))
                .expect(1)
                .mount(&server)
                .await;
        }
        let dir = tempfile::tempdir().unwrap();
        let feed_marker = dir.path().join("feed-done");
        let sitemap_marker = dir.path().join("sitemap-done");
        let prompt_file = dir.path().join("prompt");
        let script = dir.path().join("llm");
        std::fs::write(
            &script,
            r##"#!/bin/sh
[ -f "$1" ] && [ -f "$2" ] || exit 20
IFS= read -r prompt
case "$prompt" in
  'Propose '*) printf '%s' "$prompt" > "$3"; printf '%s' '{"kind":"llm"}' ;;
  *) printf '%s' '[{"url":"https://example.test/article","title":"News"}]' ;;
esac
"##,
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let config = dir.path().join("config.json");
        std::fs::write(&config, serde_json::to_vec(&serde_json::json!({"llm":{"mode":"command", "command":[script,feed_marker,sitemap_marker,prompt_file]}})).unwrap()).unwrap();
        let args = vec![
            server.uri(),
            "--config".into(),
            config.to_string_lossy().into_owned(),
            "--hints".into(),
            "structured hint".into(),
        ];
        let fetch = |url: url::Url| async {
            let response = send_standalone(
                &url,
                http::Request::new(bytes::Bytes::new()),
                8 * 1024 * 1024,
                ExecContext::StandaloneCli {
                    allow_private: true,
                },
                true,
            )
            .await?;
            if url.path() == "/feed" {
                std::fs::write(&feed_marker, "done")?;
            }
            if url.path() == "/sitemap.xml" {
                std::fs::write(&sitemap_marker, "done")?;
            }
            Ok((response, url))
        };
        let result = super::learn_feed_with_fetch(
            &args,
            &dir.path().canonicalize().unwrap().join("strategies.db"),
            &Default::default(),
            fetch,
        )
        .await
        .unwrap();
        assert_eq!(result["sample_count"], 1);
        let prompt = std::fs::read_to_string(prompt_file).unwrap();
        assert!(prompt.contains("structured hint"));
        assert!(prompt.contains("https://example.test/article"));
        let requests = server.received_requests().await.unwrap();
        assert_eq!(
            requests.iter().map(|r| r.url.path()).collect::<Vec<_>>(),
            ["/", "/feed", "/robots.txt", "/sitemap.xml"]
        );
    }

    proptest::proptest! {
        #[test]
        fn hosted_overlapping_adjacent_and_repeated_secrets_are_removed(part in "[a-z]{3,8}") {
            let secret = format!("{part}{part}");
            let body = format!("before:{part}{part}{part}:{secret}{secret}:after");
            let output = super::redact_hosted_body(&body, &secret).expect("safe response");
            proptest::prop_assert!(!output.contains(&secret));
            proptest::prop_assert!(output.contains("[REDACTED]"));
            for scalar in ["null", "0", "1"] {
                let body = format!("before:{scalar}{scalar}:after");
                let output = super::redact_hosted_body(&body, scalar).expect("safe response");
                proptest::prop_assert!(!output.contains(scalar));
                proptest::prop_assert!(super::redact_hosted_body(scalar, scalar).is_err());
            }
        }
    }

    #[test]
    fn hosted_redaction_never_reconstructs_secret() {
        let output = super::redact_hosted_body("before a%2Fb a%2fb after", "a/b").unwrap();
        assert!(!output.contains("a%2Fb") && !output.contains("a%2fb"));
        assert!(super::redact_hosted_body("REDACTED", "REDACTED").is_err());
        for secret in ["null", "0", "1"] {
            let body = format!("before:{secret}{secret}:after");
            let output = super::redact_hosted_body(&body, secret).unwrap();
            assert!(!output.contains(secret));
        }
    }

    #[test]
    fn strategy_commands_persist_revisions() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().canonicalize().unwrap().join("test.sqlite3");
        let args = |values: &[&str]| values.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
        let update = super::strategy(&args(&["update", "example", "rules"]), &path).unwrap();
        assert_eq!(update["version"], 1);
        let show = super::strategy(&args(&["show", "example"]), &path).unwrap();
        assert_eq!(show["rules"], "rules");
        let list = super::strategy(&args(&["list", "--json"]), &path).unwrap();
        assert_eq!(list[0]["name"], "example");
        assert!(super::strategy(&args(&["show", "example", "--bad"]), &path).is_err());
        let delete = super::strategy(&args(&["delete", "example"]), &path).unwrap();
        assert_eq!(delete["deleted"], true);
        assert!(super::strategy(&args(&["delete", "example"]), &path).is_err());
    }

    #[tokio::test]
    async fn fetch_requires_strategy_and_valid_count() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir
            .path()
            .canonicalize()
            .unwrap()
            .join("new/strategies.sqlite3");
        let args = vec!["https://example.com/".to_owned()];
        assert_eq!(
            super::fetch_strategy(&args, &path).await.unwrap_err(),
            "strategy not found"
        );
        let mut bad = args.clone();
        bad.extend(["--count".to_owned(), "0".to_owned()]);
        assert_eq!(
            super::fetch_strategy(&bad, &path).await.unwrap_err(),
            "invalid count"
        );
        let mut bad_learning = args;
        bad_learning.push("--hints".to_owned());
        assert!(super::learn_feed(&bad_learning, &path).await.is_err());
    }

    #[tokio::test]
    async fn unconfigured_llm_strategy_fails_before_network() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir
            .path()
            .canonicalize()
            .unwrap()
            .join("strategies.sqlite3");
        let source = "https://example.com/";
        super::strategy(
            &[
                "update".into(),
                source.into(),
                serde_json::json!({"kind":"llm", "source_url":source}).to_string(),
            ],
            &path,
        )
        .unwrap();
        assert_eq!(
            super::fetch_strategy(&[source.into()], &path)
                .await
                .unwrap_err(),
            "LLM is not configured"
        );
    }

    #[tokio::test]
    async fn workflow_rejects_hosted_backend_before_opening_store() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("absent/db.sqlite");
        let args = vec![
            "https://example.com/".into(),
            "--backend".into(),
            "zenrows".into(),
        ];
        assert_eq!(
            super::fetch_strategy(&args, &path).await.unwrap_err(),
            "backend forbidden"
        );
        assert!(!path.exists());
    }

    #[tokio::test]
    async fn fetch_rejects_invalid_retry_limit_before_store_access() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("absent/db.sqlite");
        let args = vec![
            "https://example.com/".into(),
            "--max-attempts".into(),
            "11".into(),
        ];
        assert_eq!(
            super::fetch_strategy(&args, &path).await.unwrap_err(),
            "invalid max attempts"
        );
        assert!(!path.exists());
    }
}

/// Fetch a URL through the public-address scrape connector.
pub async fn fetch(args: &[String]) -> Result<serde_json::Value, String> {
    let input = args
        .first()
        .ok_or_else(|| "fetch requires a URL".to_owned())?;
    if args.len() > 1 {
        return Err("unsupported fetch option".into());
    }
    let url = url::Url::parse(input).map_err(|_| "invalid URL".to_owned())?;
    let response = noko_plugin_web_scrape::fetch(url, http::HeaderMap::new(), 8 * 1024 * 1024)
        .await
        .map_err(|_| "fetch failed".to_owned())?;
    Ok(
        serde_json::json!({"status": response.status().as_u16(), "body": String::from_utf8_lossy(response.body())}),
    )
}

/// Fetch feed items through a persisted extraction strategy.
pub async fn fetch_strategy(
    args: &[String],
    path: &std::path::Path,
) -> Result<serde_json::Value, String> {
    fetch_strategy_with_context(
        args,
        path,
        ExecutionContext::WorkflowPlugin,
        &Default::default(),
    )
    .await
}

/// Fetch with explicit execution context and provider configuration.
pub async fn fetch_strategy_with_context(
    args: &[String],
    path: &std::path::Path,
    context: ExecutionContext,
    env: &std::collections::BTreeMap<String, String>,
) -> Result<serde_json::Value, String> {
    let (args, config, llm_options) = llm_config::options(args, env)?;
    let mut filtered = Vec::new();
    let mut attempts = 1_usize;
    let mut attempts_set = false;
    let mut relearn = false;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--max-attempts" => {
                attempts_set = true;
                attempts = args
                    .get(i + 1)
                    .ok_or("missing max attempts")?
                    .parse()
                    .map_err(|_| "invalid max attempts")?;
                if !(1..=10).contains(&attempts) {
                    return Err("invalid max attempts".into());
                }
                i += 2;
            }
            "--relearn-on-failure" => {
                relearn = true;
                i += 1;
            }
            _ => {
                filtered.push(args[i].clone());
                i += 1;
            }
        }
    }
    if relearn && !attempts_set {
        attempts = 2;
    }
    let mut remaining = attempts;
    loop {
        match fetch_strategy_once(&filtered, path, context, env, &config, &llm_options).await {
            Ok(value) => return Ok(value),
            Err(error) => {
                remaining -= 1;
                if !matches!(
                    error.as_str(),
                    "feed fetch failed"
                        | "invalid feed"
                        | "invalid JSON"
                        | "JSON path not found"
                        | "invalid CSS selector"
                ) || remaining == 0
                {
                    return Err(error);
                }
                if relearn {
                    let source = filtered.first().ok_or("fetch requires a URL")?;
                    let mut learn_args = vec![source.clone()];
                    learn_args.extend_from_slice(&llm_options);
                    learn_feed_with_env(&learn_args, path, env).await?;
                    relearn = false;
                }
            }
        }
    }
}

async fn fetch_strategy_once(
    args: &[String],
    path: &std::path::Path,
    context: ExecutionContext,
    env: &std::collections::BTreeMap<String, String>,
    config: &serde_json::Value,
    llm_options: &[String],
) -> Result<serde_json::Value, String> {
    let source = args.first().ok_or("fetch requires a URL")?;
    let mut count = 20_usize;
    let mut learn = false;
    let mut backend = noko_plugin_web_scrape::Backend::Http;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--count" => {
                count = args
                    .get(i + 1)
                    .ok_or("missing count")?
                    .parse()
                    .map_err(|_| "invalid count")?;
                if !(1..=1000).contains(&count) {
                    return Err("invalid count".into());
                }
                i += 2;
            }
            "--learn-if-missing" => {
                learn = true;
                i += 1;
            }
            "--backend" => {
                backend = match args.get(i + 1).map(String::as_str) {
                    Some("http") => noko_plugin_web_scrape::Backend::Http,
                    Some("firecrawl") => noko_plugin_web_scrape::Backend::Firecrawl,
                    Some("zenrows") => noko_plugin_web_scrape::Backend::Zenrows,
                    Some("kitesurf") => noko_plugin_web_scrape::Backend::Kitesurf,
                    Some("playwright") => noko_plugin_web_scrape::Backend::Playwright,
                    Some("agent-browser") => noko_plugin_web_scrape::Backend::AgentBrowser,
                    _ => return Err("invalid backend".into()),
                };
                i += 2;
            }
            "--pretty" => i += 1,
            _ => return Err("unsupported fetch option".into()),
        }
    }
    noko_plugin_web_scrape::authorize(backend, context, false).map_err(|_| "backend forbidden")?;
    prepare_store(path)?;
    let store = noko_plugin_web_store::StrategyStore::open(path).map_err(|e| e.to_string())?;
    let mut record = store.get(source).map_err(|e| e.to_string())?;
    if record.is_none() && learn {
        let mut learn_args = vec![source.clone()];
        learn_args.extend_from_slice(llm_options);
        learn_feed_with_env(&learn_args, path, env).await?;
        record = store.get(source).map_err(|e| e.to_string())?;
    }
    let record = record.ok_or("strategy not found")?;
    let rules: serde_json::Value =
        serde_json::from_str(&record.rules).map_err(|_| "invalid strategy")?;
    let adapter = if rules.get("kind").and_then(serde_json::Value::as_str) == Some("llm") {
        Some(llm::LlmAdapter::from_config(config, env)?.ok_or("LLM is not configured")?)
    } else {
        None
    };
    let target = rules
        .get("feed_url")
        .or_else(|| rules.get("url"))
        .or_else(|| rules.get("source_url"))
        .and_then(|v| v.as_str())
        .ok_or("invalid strategy")?;
    let url = url::Url::parse(target).map_err(|_| "invalid strategy URL")?;
    let extracted = if backend == noko_plugin_web_scrape::Backend::Http {
        let result = noko_plugin_web_scrape::fetch_with_final_url(
            url,
            http::HeaderMap::new(),
            8 * 1024 * 1024,
        )
        .await;
        match result {
            Err(_) => Err("feed fetch failed".to_owned()),
            Ok((response, final_url)) if response.status().is_success() => {
                let body = std::str::from_utf8(response.body())
                    .map_err(|_| "invalid feed encoding")?
                    .to_owned();
                strategy_extract::extract_async(
                    rules.clone(),
                    body,
                    final_url.to_string(),
                    count,
                    adapter.clone(),
                )
                .await
            }
            Ok(_) => Err("feed fetch failed".to_owned()),
        }
    } else {
        let (base_key, api_key, account_key) = match backend {
            noko_plugin_web_scrape::Backend::Firecrawl => {
                ("FIRECRAWL_BASE_URL", "FIRECRAWL_API_KEY", "")
            }
            noko_plugin_web_scrape::Backend::Zenrows => ("ZENROWS_BASE_URL", "ZENROWS_API_KEY", ""),
            noko_plugin_web_scrape::Backend::Kitesurf => (
                "KITESURF_BASE_URL",
                "KITESURF_API_KEY",
                "KITESURF_ACCOUNT_ID",
            ),
            _ => return Err("browser backend unavailable".into()),
        };
        let base = noko_plugin_web_scrape::validate_endpoint(
            env.get(base_key).ok_or("provider endpoint required")?,
        )
        .map_err(|_| "invalid hosted scraper request")?;
        let key = env.get(api_key).ok_or("provider credential required")?;
        let options = noko_plugin_web_scrape::HostedOptions {
            backend,
            base_url: &base,
            target: &url,
            api_key: key,
            account_id: env.get(account_key).map(String::as_str),
            render_js: false,
        };
        let body = noko_plugin_web_scrape::fetch_hosted_provider(
            &options,
            context,
            false,
            8 * 1024 * 1024,
        )
        .await
        .map_err(|error| {
            if error.kind() == std::io::ErrorKind::InvalidInput {
                "invalid hosted scraper request"
            } else {
                "hosted scrape failed"
            }
        })?;
        let body = redact_hosted_body(&body, key).map_err(|error| error.to_string())?;
        strategy_extract::extract_async(rules, body, url.to_string(), count, adapter).await
    };
    store
        .record_result(source, extracted.is_ok())
        .map_err(|e| e.to_string())?;
    let items = extracted?;
    Ok(serde_json::json!({"source":source,"items":items}))
}

fn redact_hosted_body(body: &str, secret: &str) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(secret);
    redactor.scrub_response(body)
}

/// Process the supported network-free collector action.
pub async fn collect(input: &[u8]) -> Result<serde_json::Value, String> {
    let config =
        noko_plugin_web_collect::CollectConfig::parse(input, None).map_err(|e| e.to_string())?;
    if config.action != noko_plugin_web_collect::Action::CompactState {
        return match config
            .options
            .get("kind")
            .and_then(serde_json::Value::as_str)
        {
            Some("index") => noko_plugin_web_collect::inspect_index(&config).await,
            Some("feed") => noko_plugin_web_collect::feed_hn::collect_feed(&config).await,
            Some("hackernews") => {
                noko_plugin_web_collect::feed_hn::collect_hacker_news(&config).await
            }
            _ => Err("invalid collection kind".into()),
        };
    }
    let state =
        noko_plugin_web_collect::initial_index_state(&config.options).map_err(|e| e.to_string())?;
    config.compact_state(state).map_err(|e| e.to_string())
}

#[cfg(test)]
mod collect_tests {
    #[tokio::test]
    async fn compact_index_and_reject_feed() {
        let options = serde_json::json!({"kind":"index", "url":"https://example.com/",
            "start":"2025-01-01T00:00:00Z", "end":"2025-01-02T00:00:00Z",
            "index":{"linkPattern":"^/articles/.*$"}});
        let input = serde_json::json!({"action":"compact-state", "options":options});
        let output = super::collect(input.to_string().as_bytes()).await.unwrap();
        assert_eq!(output["kind"], "web-collection-state");
        assert_eq!(output["state"], serde_json::json!({}));
        assert_eq!(output["when"]["always"], true);
        let mut with_previous = input.clone();
        with_previous["options"]["previous"] =
            serde_json::json!({"seen":{"a":{"seen_at":"2025-01-01T00:00:00Z"}}});
        let preserved = super::collect(with_previous.to_string().as_bytes())
            .await
            .unwrap();
        assert!(preserved["state"]["seen"].get("a").is_some());
        with_previous["options"]["previous"]["_webCollection"] = serde_json::json!({"scope":"old"});
        with_previous["options"]["previous"]["custom"] = serde_json::json!(7);
        let reset = super::collect(with_previous.to_string().as_bytes())
            .await
            .unwrap();
        assert!(reset["state"].get("seen").is_none());
        assert_eq!(reset["state"]["custom"], 7);
        assert!(
            super::collect(br#"{"action":"compact-state","options":{"kind":"feed"}}"#)
                .await
                .is_err()
        );
    }
}

#[cfg(test)]
mod rest_tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn rest_status_flag_and_workflow_private_rejection() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/", listener.local_addr().unwrap());
        let args = vec![url.clone(), "--allow-private-network".into()];
        assert!(
            rest_with_context(&args, ExecutionContext::WorkflowPlugin)
                .await
                .is_err()
        );
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut request = [0; 4096];
                assert!(stream.read(&mut request).await.unwrap() > 0);
                stream.write_all(b"HTTP/1.1 422 Unprocessable Entity\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await.unwrap();
            }
        });
        let context = ExecutionContext::StandaloneCli {
            allow_private: true,
        };
        assert_eq!(rest_with_context(&args, context).await.unwrap().1, 0);
        let mut fail_args = args;
        fail_args.push("--fail-on-http-error".into());
        assert_eq!(rest_with_context(&fail_args, context).await.unwrap().1, 5);
        server.await.unwrap();
    }
}
