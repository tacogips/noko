#![forbid(unsafe_code)]

mod strategy_extract;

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
                let value = args.get(i + 1).ok_or("missing config path")?;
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
        "show" => noko_plugin_web_core::config::load(&path).map_err(|e| e.to_string()),
        _ => Err("invalid config operation".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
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
    let source = args.first().ok_or("strategy learn requires a URL")?;
    let mut limit = 20_usize;
    let mut hints = None;
    let mut schema = None;
    let mut index = 1;
    while index < args.len() {
        let value = args.get(index + 1).ok_or("missing learning option value")?;
        match args[index].as_str() {
            "--count" => {
                limit = value.parse().map_err(|_| "invalid count")?;
                if !(1..=1000).contains(&limit) {
                    return Err("invalid count".into());
                }
            }
            "--hints" if value.len() <= 65536 => hints = Some(value.clone()),
            "--schema-file" => {
                let bytes = std::fs::read(value).map_err(|_| "cannot read schema")?;
                if bytes.len() > 1024 * 1024 {
                    return Err("schema too large".into());
                }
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
    let (response, final_url) =
        noko_plugin_web_scrape::fetch_with_final_url(url, http::HeaderMap::new(), 8 * 1024 * 1024)
            .await
            .map_err(|_| "source fetch failed")?;
    if !response.status().is_success() {
        return Err("source fetch failed".into());
    }
    let text = std::str::from_utf8(response.body()).map_err(|_| "invalid source encoding")?;
    let mut feed_url = final_url.clone();
    let mut parsed = noko_plugin_web_strategy::extract_feed(text, final_url.as_str(), limit);
    if parsed.is_err() {
        let candidates = noko_plugin_web_learn::discover_feeds(final_url.as_str(), text)
            .map_err(|_| "feed discovery failed")?;
        let mut found = None;
        for candidate in candidates.into_iter().take(10) {
            let result = noko_plugin_web_scrape::fetch_with_final_url(
                candidate,
                http::HeaderMap::new(),
                8 * 1024 * 1024,
            )
            .await;
            if let Ok((response, target)) = result
                && response.status().is_success()
                && let Ok(body) = std::str::from_utf8(response.body())
                && let Ok(items) =
                    noko_plugin_web_strategy::extract_feed(body, target.as_str(), limit)
            {
                found = Some((target, items));
                break;
            }
        }
        let (target, items) = found.ok_or("no valid feed found")?;
        feed_url = target;
        parsed = Ok(items);
    }
    let items = parsed.map_err(|_| "invalid feed")?;
    if let Some(schema) = &schema {
        for item in &items {
            let value = serde_json::json!({"url":item.url, "title":item.title, "published":item.published.map(|t|t.to_rfc3339())});
            noko_plugin_web_core::model::validate_schema(schema, &value)
                .map_err(|_| "sample does not match schema")?;
        }
    }
    let count = items.len();
    let rules = serde_json::json!({"kind":"feed", "source_url":source, "feed_url":feed_url.as_str(), "hints":hints, "schema":schema});
    prepare_store(path)?;
    let mut store = noko_plugin_web_store::StrategyStore::open(path).map_err(|e| e.to_string())?;
    let version = store
        .save(source, &rules.to_string())
        .map_err(|e| e.to_string())?;
    Ok(
        serde_json::json!({"name":source, "version":version, "strategy":rules, "sample_count":count}),
    )
}

#[cfg(test)]
mod strategy_tests {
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

/// Dispatch one REST request using explicit command arguments.
pub async fn rest(args: &[String]) -> Result<(serde_json::Value, i32), String> {
    rest_with_context(
        args,
        noko_plugin_web_core::ssrf::ExecContext::WorkflowPlugin,
    )
    .await
}

/// Dispatch a REST request with an explicitly supplied execution context.
pub async fn rest_with_context(
    args: &[String],
    context: noko_plugin_web_core::ssrf::ExecContext,
) -> Result<(serde_json::Value, i32), String> {
    use http::{HeaderMap, HeaderName, HeaderValue, Method};
    use noko_plugin_web_rest::{Auth, apply_auth, dispatch_with_context, exit_code};
    let input = args
        .first()
        .ok_or_else(|| "rest requires a URL".to_owned())?;
    let mut url = url::Url::parse(input).map_err(|_| "invalid URL".to_owned())?;
    let mut method = Method::GET;
    let mut headers = HeaderMap::new();
    let mut body = Vec::new();
    let mut auth: Option<(String, String)> = None;
    let mut fail = false;
    let mut allow_private = false;
    let mut index = 1;
    while index < args.len() {
        let key = args[index].as_str();
        if key == "--fail-on-http-error" {
            fail = true;
            index += 1;
            continue;
        }
        if key == "--allow-private-network" {
            allow_private = true;
            index += 1;
            continue;
        }
        let value = args
            .get(index + 1)
            .ok_or_else(|| "missing option value".to_owned())?;
        match key {
            "--method" => {
                method =
                    Method::from_bytes(value.as_bytes()).map_err(|_| "invalid method".to_owned())?
            }
            "--header" => {
                let (name, value) = value
                    .split_once(':')
                    .ok_or_else(|| "invalid header".to_owned())?;
                let name = HeaderName::from_bytes(name.trim().as_bytes())
                    .map_err(|_| "invalid header".to_owned())?;
                let value =
                    HeaderValue::from_str(value.trim()).map_err(|_| "invalid header".to_owned())?;
                headers.append(name, value);
            }
            "--query" => {
                let (name, value) = value
                    .split_once('=')
                    .ok_or_else(|| "invalid query".to_owned())?;
                url.query_pairs_mut().append_pair(name, value);
            }
            "--body" => body = value.as_bytes().to_vec(),
            "--body-file" => {
                body = std::fs::read(value).map_err(|_| "cannot read body file".to_owned())?
            }
            "--bearer" | "--basic" | "--api-key" => auth = Some((key.to_owned(), value.clone())),
            _ => return Err("unknown REST option".into()),
        }
        index += 2;
    }
    if let Some((kind, value)) = auth.as_ref() {
        match kind.as_str() {
            "--bearer" => apply_auth(&mut headers, Auth::Bearer(value)),
            "--basic" => {
                let (user, password) = value
                    .split_once(':')
                    .ok_or_else(|| "invalid basic authentication".to_owned())?;
                apply_auth(&mut headers, Auth::Basic(user, password))
            }
            "--api-key" => {
                let (name, secret) = value
                    .split_once(':')
                    .ok_or_else(|| "invalid API key".to_owned())?;
                let name = HeaderName::from_bytes(name.as_bytes())
                    .map_err(|_| "invalid API key header".to_owned())?;
                apply_auth(&mut headers, Auth::ApiKey(&name, secret))
            }
            _ => unreachable!(),
        }
        .map_err(|_| "invalid authentication".to_owned())?;
    }
    let response =
        dispatch_with_context(&url, method, headers, body.into(), context, allow_private)
            .await
            .map_err(|_| "REST request failed".to_owned())?;
    let code = exit_code(response.status(), fail);
    let headers: Vec<_> = response
        .headers()
        .iter()
        .map(|(k, v)| (k.as_str(), v.to_str().unwrap_or("")))
        .collect();
    Ok((
        serde_json::json!({"status": response.status().as_u16(), "headers": headers,
        "body": String::from_utf8_lossy(response.body())}),
        code,
    ))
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
        match fetch_strategy_once(&filtered, path, context, env).await {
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
                    learn_feed(std::slice::from_ref(source), path).await?;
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
        learn_feed(std::slice::from_ref(source), path).await?;
        record = store.get(source).map_err(|e| e.to_string())?;
    }
    let record = record.ok_or("strategy not found")?;
    let rules: serde_json::Value =
        serde_json::from_str(&record.rules).map_err(|_| "invalid strategy")?;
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
        result
            .map_err(|_| "feed fetch failed".to_owned())
            .and_then(|(response, final_url)| {
                if !response.status().is_success() {
                    return Err("feed fetch failed".into());
                }
                let body =
                    std::str::from_utf8(response.body()).map_err(|_| "invalid feed encoding")?;
                strategy_extract::extract(&rules, body, final_url.as_str(), count)
            })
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
        let base = url::Url::parse(env.get(base_key).ok_or("provider endpoint required")?)
            .map_err(|_| "invalid provider endpoint")?;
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
        .map_err(|_| "hosted scrape failed")?;
        let body = body.replace(key, "[redacted]");
        strategy_extract::extract(&rules, &body, url.as_str(), count)
    };
    store
        .record_result(source, extracted.is_ok())
        .map_err(|e| e.to_string())?;
    let items = extracted?;
    Ok(serde_json::json!({"source":source,"items":items}))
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
