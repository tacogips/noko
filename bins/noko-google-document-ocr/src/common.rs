#[path = "input.rs"]
mod input;

use noko_google_auth::{
    env::{self, ClientSource, ProfileName},
    product::GoogleProduct,
    storage::{FsafePrivateStorage, GoogleOAuthTokenCodec, PrivateStorage, ProviderSelection},
};
use noko_plugin_gocr_cli::{Executable, OcrTierDispatcher};
use noko_plugin_gocr_cli::{bytes::Bytes, http, serde_json};
use noko_plugin_gocr_core::{OcrTransport, discovery::DiscoveryVersion};
use std::{collections::BTreeMap, io::Write, path::Path, sync::Arc};
use tokio_util::sync::CancellationToken;

struct Dispatcher;

impl OcrTierDispatcher for Dispatcher {
    fn dispatch(
        &self,
        tier: Executable,
        method: &str,
        options: &[String],
    ) -> Result<String, String> {
        let runtime =
            tokio::runtime::Runtime::new().map_err(|_| "runtime unavailable".to_owned())?;
        runtime.block_on(dispatch(tier, method, options))
    }
}

struct Options {
    version: DiscoveryVersion,
    location: String,
    params: Vec<(String, String)>,
    query: Vec<(String, String)>,
    body: String,
    body_source: Option<String>,
    file: Option<String>,
    mime_type: Option<String>,
    profile: Option<ProfileName>,
    all_pages: bool,
    wait: bool,
    timeout: std::time::Duration,
    interval: std::time::Duration,
}

fn parse_options(options: &[String]) -> Result<Options, String> {
    let mut parsed = Options {
        version: DiscoveryVersion::V1,
        location: String::new(),
        params: Vec::new(),
        query: Vec::new(),
        body: "{}".into(),
        body_source: None,
        file: None,
        mime_type: None,
        profile: None,
        all_pages: false,
        wait: false,
        timeout: std::time::Duration::from_secs(120),
        interval: std::time::Duration::from_secs(1),
    };
    let mut i = 0;
    while i < options.len() {
        let flag = options[i].as_str();
        if flag == "--all-pages" || flag == "--wait" {
            let selected = if flag == "--all-pages" {
                &mut parsed.all_pages
            } else {
                &mut parsed.wait
            };
            if *selected {
                return Err("duplicate option".into());
            }
            *selected = true;
            i += 1;
            continue;
        }
        let value = options
            .get(i + 1)
            .filter(|value| !value.starts_with("--"))
            .ok_or("option requires a value")?;
        match flag {
            "--api-version" => {
                parsed.version = match value.as_str() {
                    "v1" => DiscoveryVersion::V1,
                    "v1beta3" => DiscoveryVersion::V1beta3,
                    _ => return Err("invalid API version".into()),
                }
            }
            "--timeout" | "--poll-interval" => {
                let seconds: f64 = value.parse().map_err(|_| "invalid timing value")?;
                if !seconds.is_finite() || seconds <= 0.0 || seconds > 86_400.0 {
                    return Err("invalid timing value".into());
                }
                let duration = std::time::Duration::from_secs_f64(seconds);
                if duration.is_zero() {
                    return Err("invalid timing value".into());
                }
                if flag == "--timeout" {
                    parsed.timeout = duration;
                } else {
                    parsed.interval = duration;
                }
            }
            "--location" if parsed.location.is_empty() => parsed.location = value.clone(),
            "--profile" if parsed.profile.is_none() => {
                parsed.profile = Some(ProfileName::parse(value).map_err(|_| "invalid profile")?)
            }
            "--file" if parsed.file.is_none() && !value.is_empty() => {
                parsed.file = Some(value.clone())
            }
            "--mime-type" if parsed.mime_type.is_none() && !value.is_empty() => {
                parsed.mime_type = Some(value.clone())
            }
            "--body" if parsed.body_source.is_none() && !value.is_empty() => {
                parsed.body_source = Some(value.clone());
            }
            "--param" => {
                let (key, value) = value
                    .split_once('=')
                    .ok_or("parameter must use name=value")?;
                if key.is_empty() {
                    return Err("invalid parameter".into());
                }
                parsed.params.push((key.to_owned(), value.to_owned()));
            }
            "--query" => {
                let (key, value) = value.split_once('=').ok_or("query must use name=value")?;
                if key.is_empty() {
                    return Err("invalid query".into());
                }
                parsed.query.push((key.to_owned(), value.to_owned()));
            }
            _ => return Err("unknown or repeated option".into()),
        }
        i += 2;
    }
    if parsed.all_pages && parsed.wait {
        return Err("pagination and waiting cannot be combined".into());
    }
    input::validate_sources(parsed.body_source.as_deref(), parsed.file.as_deref())
        .map_err(str::to_owned)?;
    Ok(parsed)
}

#[allow(unexpected_cfgs)] // The loopback seam is only enabled in the full binary.
async fn dispatch(tier: Executable, method_id: &str, options: &[String]) -> Result<String, String> {
    if method_id == "auth" {
        return hosted_auth(options).await;
    }
    let mut options = parse_options(options)?;
    let spec =
        noko_plugin_gocr_core::find_method(options.version, method_id)?.ok_or("unknown method")?;
    if options.location.is_empty() {
        options.location = "us".into();
    }
    let mut parameters = options.params.clone();
    parameters.extend(options.query.iter().cloned());
    let (paths, query) = spec.validate_parameters(&parameters)?;
    options.query = query;
    if options.file.is_some() != options.mime_type.is_some()
        || (options.file.is_some()
            && (tier != Executable::Writer || !method_id.ends_with(".process")))
    {
        return Err("file and MIME type require a writer process request".into());
    }
    if let Some(source) = options.body_source.as_deref() {
        let raw = input::read_input(source).map_err(str::to_owned)?;
        let body = String::from_utf8(raw).map_err(|_| "invalid JSON body")?;
        let _: serde_json::Value = serde_json::from_str(&body).map_err(|_| "invalid JSON body")?;
        options.body = body;
    }
    match (options.file.as_deref(), options.mime_type.as_deref()) {
        (Some(file), Some(mime))
            if tier == Executable::Writer && method_id.ends_with(".process") =>
        {
            // Refuse conflicting document fields before opening the requested file.
            document_body!(&options.body, &[] as &[u8], mime)?;
            let bytes = input::read_input(file).map_err(str::to_owned)?;
            options.body = document_body!(&options.body, &bytes, mime)?;
        }
        (None, None) => (),
        _ => return Err("file and MIME type require a writer process request".into()),
    }
    // Reject invalid workflows before loading any credentials.
    if options.all_pages && (tier != Executable::Reader || !spec.is_pageable()) {
        return Err("pagination is available only for pageable reader methods".into());
    }
    if options.wait
        && !(tier == Executable::Writer
            || (tier == Executable::Reader && method_id.ends_with("operations.get")))
    {
        return Err("waiting requires a writer or operation reader".into());
    }
    if options.all_pages
        && (options.query.iter().any(|(key, _)| key == "pageToken")
            || serde_json::from_str::<serde_json::Value>(&options.body)
                .map_err(|_| "invalid body")?
                .get("pageToken")
                .is_some())
    {
        return Err("initial page token is not allowed".into());
    }
    if options.wait && tier == Executable::Reader && !paths.contains_key("name") {
        return Err("operation name is required".into());
    }
    let host =
        noko_plugin_gocr_core::host_for_location(&options.location).map_err(str::to_owned)?;
    let path = noko_plugin_gocr_core::expand_path(&spec.path, &paths, &options.location)
        .map_err(str::to_owned)?;
    #[allow(unused_mut)]
    let mut url = format!("https://{host}/{}", path.trim_start_matches('/'));
    #[cfg(feature = "loopback-test")]
    if let Ok(origin) = std::env::var("NOKO_GOCR_TEST_LOOPBACK") {
        let parsed =
            noko_httpx::validate_endpoint(&origin).map_err(|_| "invalid loopback origin")?;
        if parsed.scheme() != "http"
            || parsed.host_str() != Some("127.0.0.1")
            || !parsed.username().is_empty()
            || parsed.password().is_some()
            || parsed.query().is_some()
            || parsed.fragment().is_some()
            || parsed.path() != "/"
        {
            return Err("invalid loopback origin".into());
        }
        url = format!("{origin}/{}", path.trim_start_matches('/'));
    }
    let http_method = http::Method::from_bytes(spec.http_method.as_bytes())
        .map_err(|_| "invalid request method")?;
    let env: noko_tool_kit::EnvMap = std::env::vars().collect();
    let cancel = CancellationToken::new();
    let token = resolve_token(&env, options.profile.as_ref(), tier, cancel.clone()).await?;
    let authorization = http::HeaderValue::from_str(&format!("Bearer {}", token.expose_secret()))
        .map_err(|_| "invalid access token")?;
    let transport = OcrTransport::default();
    if options.all_pages {
        let mut pages = Vec::new();
        let mut seen = std::collections::HashSet::new();
        let mut query = options.query.clone();
        let mut body = options.body.clone();
        let body_token = spec.id.ends_with(".listDocuments");
        loop {
            let text = send_request(
                tier,
                method_id,
                &transport,
                &cancel,
                &http_method,
                &url,
                &query,
                &body,
                &authorization,
                options.timeout,
            )
            .await?;
            let page: serde_json::Value =
                serde_json::from_str(&text).map_err(|_| "invalid provider response")?;
            let next = match page.get("nextPageToken") {
                None | Some(serde_json::Value::Null) => String::new(),
                Some(serde_json::Value::String(value)) => value.clone(),
                _ => return Err("invalid page token".into()),
            };
            let mut page = page;
            page.sort_all_objects();
            pages.push(page);
            if next.is_empty() {
                let output =
                    serde_json::to_string(&pages).map_err(|_| "invalid provider response")?;
                return scrub_output(&output, token.expose_secret())
                    .map_err(|_| redaction_error(token.expose_secret()));
            }
            if pages.len() >= 10_000 {
                return Err("page limit exceeded".into());
            }
            if !seen.insert(next.clone()) {
                return Err("repeated page token".into());
            }
            if body_token {
                body = next_page_body(&body, next)?;
            } else {
                query.retain(|(key, _)| key != "pageToken");
                query.push(("pageToken".into(), next));
            }
        }
    }
    if options.wait {
        let deadline = tokio::time::Instant::now()
            .checked_add(options.timeout)
            .ok_or("invalid deadline")?;
        let name = if tier == Executable::Writer {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                return Err("operation deadline exceeded".into());
            }
            let initial = send_request(
                tier,
                method_id,
                &transport,
                &cancel,
                &http_method,
                &url,
                &options.query,
                &options.body,
                &authorization,
                remaining.min(std::time::Duration::from_secs(120)),
            )
            .await?;
            let operation: serde_json::Value =
                serde_json::from_str(&initial).map_err(|_| "invalid operation response")?;
            operation
                .get("name")
                .and_then(serde_json::Value::as_str)
                .filter(|s| !s.is_empty())
                .ok_or("operation name is missing")?
                .to_owned()
        } else {
            paths
                .get("name")
                .ok_or("operation name is required")?
                .clone()
        };
        let poll_method = if name.contains("/locations/") {
            "projects.locations.operations.get"
        } else {
            "projects.operations.get"
        };
        let poll = noko_plugin_gocr_core::find_method(options.version, poll_method)?
            .ok_or("operation method unavailable")?;
        let params = BTreeMap::from([("name".into(), name.clone())]);
        let poll_path = noko_plugin_gocr_core::expand_path(&poll.path, &params, &options.location)
            .map_err(str::to_owned)?;
        let poll_url = format!("https://{host}/{}", poll_path.trim_start_matches('/'));
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                return Err("operation deadline exceeded".into());
            }
            let text = send_request(
                Executable::Reader,
                &poll.id,
                &transport,
                &cancel,
                &http::Method::GET,
                &poll_url,
                &[],
                "{}",
                &authorization,
                remaining.min(std::time::Duration::from_secs(120)),
            )
            .await?;
            let operation: serde_json::Value =
                serde_json::from_str(&text).map_err(|_| "invalid operation response")?;
            if operation.get("name").and_then(serde_json::Value::as_str) != Some(name.as_str()) {
                return Err("operation name changed".into());
            }
            if operation.get("done").and_then(serde_json::Value::as_bool) == Some(true) {
                if operation.get("error").is_some_and(|value| !value.is_null()) {
                    return Err("operation failed".into());
                }
                return scrub_output(&text, token.expose_secret())
                    .map_err(|_| redaction_error(token.expose_secret()));
            }
            if operation.get("error").is_some_and(|value| !value.is_null()) {
                return Err("invalid operation response".into());
            }
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                return Err("operation deadline exceeded".into());
            }
            tokio::time::sleep(options.interval.min(remaining)).await;
        }
    }
    send_request(
        tier,
        method_id,
        &transport,
        &cancel,
        &http_method,
        &url,
        &options.query,
        &options.body,
        &authorization,
        options.timeout,
    )
    .await
    .and_then(|output| {
        scrub_output(&output, token.expose_secret())
            .map_err(|_| redaction_error(token.expose_secret()))
    })
}

fn next_page_body(body: &str, token: String) -> Result<String, String> {
    let mut value: serde_json::Value = serde_json::from_str(body).map_err(|_| "invalid body")?;
    value
        .as_object_mut()
        .ok_or("invalid body")?
        .insert("pageToken".into(), token.into());
    value.sort_all_objects();
    serde_json::to_string(&value).map_err(|_| "invalid body".into())
}

fn redaction_error(token: &str) -> String {
    let diagnostic = serde_json::json!({"ok":false,"error":{"code":"REDACTION_FAILURE","message":"Unable to safely render output","exitCode":2}}).to_string();
    if token.is_empty() || !diagnostic.contains(token) {
        "redaction failed".into()
    } else {
        "redaction failed silent".into()
    }
}

fn scrub_output(output: &str, token: &str) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(token);
    redactor.scrub_json_response(output)
}

#[allow(clippy::too_many_arguments)]
async fn send_request(
    tier: Executable,
    method_id: &str,
    transport: &OcrTransport,
    cancel: &CancellationToken,
    method: &http::Method,
    base_url: &str,
    query: &[(String, String)],
    body: &str,
    authorization: &http::HeaderValue,
    timeout: std::time::Duration,
) -> Result<String, String> {
    let mut url = base_url.to_owned();
    if !query.is_empty() {
        url.push('?');
        url.push_str(
            &query
                .iter()
                .map(|(key, value)| {
                    format!(
                        "{}={}",
                        noko_oauth::percent_encode_rfc3986(key),
                        noko_oauth::percent_encode_rfc3986(value)
                    )
                })
                .collect::<Vec<_>>()
                .join("&"),
        );
    }
    let uri: http::Uri = url.parse().map_err(|_| "invalid request URI")?;
    let request = http::Request::builder()
        .method(method.clone())
        .uri(uri)
        .header(http::header::AUTHORIZATION, authorization.clone())
        .header(http::header::CONTENT_TYPE, "application/json")
        .body(Bytes::copy_from_slice(body.as_bytes()))
        .map_err(|_| "invalid request")?;
    let response = tokio::time::timeout(timeout, async {
        dispatch_tier!(tier, transport, method_id, request, cancel)
    })
    .await;
    let (status, body) = match response {
        Ok(value) => value?,
        Err(_) if tier != Executable::Reader => {
            return Err(noko_plugin_gocr_core::error_envelope(
                noko_plugin_gocr_core::OcrCapability::Writer,
                true,
                "request timed out",
            )
            .to_string());
        }
        Err(_) => return Err("request timed out".into()),
    };
    if !status.is_success() {
        return Err("provider rejected request".into());
    }
    String::from_utf8(body).map_err(|_| "invalid provider response".into())
}

async fn resolve_token(
    env: &noko_tool_kit::EnvMap,
    profile: Option<&ProfileName>,
    tier: Executable,
    cancel: CancellationToken,
) -> Result<noko_google_auth::SecretString, String> {
    use noko_google_auth::{
        bootstrap::Bootstrap,
        client_config::{OAuthClientConfig, validate_full_client},
        gcloud::TokioProcessRunner,
    };
    let role = match tier {
        Executable::Reader => "reader",
        Executable::Writer => "writer",
        Executable::Deleter => "deleter",
        Executable::Full => return Err("invalid tier".into()),
    };
    let bootstrap = Bootstrap::resolve(
        GoogleProduct::Ocr,
        role,
        profile.map(ProfileName::as_str),
        None,
        env,
        FsafePrivateStorage::default(),
        TokioProcessRunner,
    )
    .map_err(|_| "authentication configuration failed")?;
    let storage = Arc::new(FsafePrivateStorage::default());
    let client = env::oauth_client_source(env, GoogleProduct::Ocr, profile)
        .map_err(|_| "authentication configuration failed")?;
    let config = match client {
        Some(ClientSource::Json(value)) => Some(
            validate_full_client(value.as_bytes())
                .map_err(|_| "authentication configuration failed")?,
        ),
        Some(ClientSource::Path(path)) => Some(
            validate_full_client(
                &storage
                    .read(Path::new(path))
                    .map_err(|_| "authentication configuration failed")?,
            )
            .map_err(|_| "authentication configuration failed")?,
        ),
        None => None,
    };
    let (id, secret) = match config {
        Some(OAuthClientConfig::Installed { client_id, .. }) => (client_id, None),
        Some(OAuthClientConfig::Web {
            client_id,
            client_secret,
            ..
        }) => (client_id, Some(client_secret)),
        None => ("unconfigured".into(), None),
    };
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let codec = GoogleOAuthTokenCodec::new(
        id,
        secret,
        Arc::new(noko_oauth::HttpxOAuthTransport::new()),
        clock.clone(),
    )
    .map_err(|_| "authentication configuration failed")?;
    let dir = bootstrap.profile_dir;
    let selection = ProviderSelection {
        explicit: None,
        stored_path: dir.join("token.json"),
        legacy_path: dir.join("legacy-token.json"),
        revocation_sentinel: dir.join("token.revoked"),
        storage,
        codec: Arc::new(codec),
        clock,
        cancel,
    };
    let (_, provider) = noko_plugin_gocr_auth::select_ocr_provider(
        env,
        profile,
        selection,
        noko_google_auth::OAuthClient::default(),
    )
    .await
    .map_err(|_| "authentication required")?;
    provider
        .token(false)
        .await
        .map_err(|_| "authentication required".into())
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match noko_plugin_gocr_cli::run(&args, EXECUTABLE, NAME, &Dispatcher) {
        Ok(output) => {
            let kind = args.first().map(String::as_str);
            let wrap = matches!(kind, Some("methods" | "reader" | "writer" | "deleter"));
            let rendered = if wrap {
                if serde_json::from_str::<serde_json::Value>(&output).is_err() {
                    std::process::exit(4);
                }
                let command = if matches!(kind, Some("reader" | "writer" | "deleter")) {
                    args.iter().take(2).cloned().collect::<Vec<_>>().join(" ")
                } else {
                    args[0].clone()
                };
                let name = serde_json::to_string(&command).unwrap_or_else(|_| "null".into());
                format!("{{\"ok\":true,\"command\":{name},\"data\":{output}}}\n")
            } else {
                output
            };
            if std::io::stdout().write_all(rendered.as_bytes()).is_err() {
                std::process::exit(1);
            }
        }
        Err(message) => {
            if message == "redaction failed silent" {
                std::process::exit(2);
            }
            let unknown = serde_json::from_str::<serde_json::Value>(&message)
                .ok()
                .and_then(|v| {
                    v.get("error")
                        .and_then(|e| e.get("outcomeUnknown"))
                        .and_then(serde_json::Value::as_bool)
                })
                .unwrap_or(false);
            let (code, exit, safe_message) = if message == "redaction failed" {
                ("REDACTION_FAILURE", 2, "Unable to safely render output")
            } else if message == "invalid loopback origin" {
                ("invalid_argument", 2, "Invalid loopback origin")
            } else if message.contains("unavailable") || message.contains("denied") {
                ("CAPABILITY_DENIED", 5, "Capability denied")
            } else if message.contains("authentication") {
                ("AUTH_REQUIRED", 4, "Authentication required")
            } else if message.contains("operation failed") {
                ("operation_failed", 5, "Operation failed")
            } else if message.contains("deadline") {
                ("operation_timeout", 6, "Operation timed out")
            } else if unknown
                || message.contains("provider")
                || message.contains("transport")
                || message.contains("request timed out")
            {
                ("provider", 4, "Request failed")
            } else {
                ("invalid_argument", 2, "Invalid request")
            };
            let mut error = serde_json::json!({"code":code,"message":safe_message,"exitCode":exit});
            if unknown {
                error["outcomeUnknown"] = true.into();
            }
            let mut output = serde_json::json!({"ok":false,"error":error});
            output.sort_all_objects();
            eprintln!("{output}");
            std::process::exit(exit);
        }
    }
}

fn auth_tier() -> Executable {
    match EXECUTABLE {
        Executable::Full => Executable::Writer,
        tier => tier,
    }
}

fn auth_role() -> &'static str {
    match auth_tier() {
        Executable::Reader => "reader",
        Executable::Writer => "writer",
        Executable::Deleter => "deleter",
        Executable::Full => "writer",
    }
}

fn selected_auth_profile(options: &[String]) -> Result<Option<ProfileName>, String> {
    if options.first().map(String::as_str) == Some("revoke") {
        let mut args = vec!["auth".to_owned()];
        args.extend_from_slice(options);
        return noko_google_auth::bootstrap::validate_revoke_selection(GoogleProduct::Ocr, &args)
            .map(Some)
            .map_err(|_| "invalid authentication selection".into());
    }
    let mut profile = None;
    let mut i = 1;
    while i < options.len() {
        match options[i].as_str() {
            "--profile" | "--credential" | "--oauth-profile" if profile.is_none() => {
                i += 1;
                profile = Some(
                    ProfileName::parse(options.get(i).ok_or("invalid authentication selection")?)
                        .map_err(|_| "invalid authentication selection")?,
                );
            }
            "--no-browser" | "--no-open" => (),
            _ => return Err("invalid authentication selection".into()),
        }
        i += 1;
    }
    Ok(profile)
}

async fn hosted_auth(options: &[String]) -> Result<String, String> {
    use noko_google_auth::{
        bootstrap::{Bootstrap, BootstrapMiddleware},
        gcloud::TokioProcessRunner,
    };
    use noko_tool_kit::Runner;
    let profile = selected_auth_profile(options)?;
    let env: noko_tool_kit::EnvMap = std::env::vars().collect();
    let bootstrap = Bootstrap::resolve(
        GoogleProduct::Ocr,
        auth_role(),
        profile.as_ref().map(ProfileName::as_str),
        None,
        &env,
        FsafePrivateStorage::default(),
        TokioProcessRunner,
    )
    .map_err(|_| "authentication configuration failed")?;
    let middleware = BootstrapMiddleware {
        bootstrap,
        next: NativeAuthRunner,
    };
    let mut args = vec!["auth".to_owned()];
    args.extend_from_slice(options);
    let result = middleware
        .run(CancellationToken::new(), &args, &env, None)
        .await;
    if result.exit_code != 0 {
        return Err("authentication failed".into());
    }
    String::from_utf8(result.stdout).map_err(|_| "invalid authentication response".into())
}

struct NativeAuthRunner;
impl noko_tool_kit::Runner for NativeAuthRunner {
    fn run<'a>(
        &'a self,
        cancel: CancellationToken,
        args: &'a [String],
        env: &'a noko_tool_kit::EnvMap,
        _stdin: Option<&'a mut (dyn tokio::io::AsyncRead + Unpin + Send)>,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = noko_tool_kit::RunResult> + Send + 'a>>
    {
        Box::pin(async move {
            match native_auth(args, env, cancel).await {
                Ok(()) => noko_tool_kit::RunResult {
                    stdout: b"{\"status\":\"ok\"}\n".to_vec(),
                    stderr: vec![],
                    exit_code: 0,
                },
                Err(()) => noko_tool_kit::RunResult {
                    stdout: vec![],
                    stderr: b"Authentication failed\n".to_vec(),
                    exit_code: 4,
                },
            }
        })
    }
}

async fn native_auth(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
    cancel: CancellationToken,
) -> Result<(), ()> {
    use noko_google_auth::{bootstrap::Bootstrap, gcloud::TokioProcessRunner};
    let action = args.get(1).ok_or(())?;
    let revoke_profile = if action == "revoke" {
        Some(
            noko_google_auth::bootstrap::validate_revoke_selection(GoogleProduct::Ocr, args)
                .map_err(|_| ())?,
        )
    } else {
        None
    };
    let mut profile = None;
    let mut no_browser = false;
    let mut index = 2;
    while index < args.len() {
        match args[index].as_str() {
            "--profile" | "--credential" | "--oauth-profile" if profile.is_none() => {
                index += 1;
                profile = Some(ProfileName::parse(args.get(index).ok_or(())?).map_err(|_| ())?);
            }
            "--confirm-credential" if action == "revoke" => {
                index += 1;
                args.get(index).ok_or(())?;
            }
            "--no-browser" | "--no-open" if !no_browser => no_browser = true,
            _ => return Err(()),
        }
        index += 1;
    }
    let bootstrap = Bootstrap::resolve(
        GoogleProduct::Ocr,
        auth_role(),
        profile.as_ref().map(ProfileName::as_str),
        None,
        env,
        FsafePrivateStorage::default(),
        TokioProcessRunner,
    )
    .map_err(|_| ())?;
    match action.as_str() {
        "login" => {
            native_login(
                env,
                profile.as_ref(),
                &bootstrap.profile_dir,
                no_browser,
                cancel,
            )
            .await
        }
        "status" => resolve_token(env, profile.as_ref(), auth_tier(), cancel)
            .await
            .map(|_| ())
            .map_err(|_| ()),
        "logout" => {
            if env::external_source(env, GoogleProduct::Ocr, profile.as_ref())
                .map_err(|_| ())?
                .is_some()
            {
                return Err(());
            }
            let storage = FsafePrivateStorage::default();
            let path = bootstrap.profile_dir.join("token.json");
            let guard = storage.lock_refresh(&path, cancel).await.map_err(|_| ())?;
            storage
                .write(&bootstrap.profile_dir.join("token.revoked"), b"revoked\n")
                .map_err(|_| ())?;
            match storage.delete(&path) {
                Ok(()) | Err(noko_google_auth::storage::StorageError::NotFound) => {
                    drop(guard);
                    Ok(())
                }
                Err(_) => Err(()),
            }
        }
        "revoke" => {
            let selected = revoke_profile.as_ref().ok_or(())?;
            if profile.as_ref() != Some(selected)
                || env::external_source(env, GoogleProduct::Ocr, Some(selected))
                    .map_err(|_| ())?
                    .is_some()
            {
                return Err(());
            }
            noko_plugin_gocr_auth::revoke_stored_token(
                &FsafePrivateStorage::default(),
                &bootstrap.profile_dir,
                &noko_oauth::HttpxOAuthTransport::new(),
                cancel,
            )
            .await
            .map_err(|_| ())
        }
        _ => Err(()),
    }
}

struct AuthProgress;
impl noko_tool_kit::ProgressWriter for AuthProgress {
    fn write_progress(&self, message: &str) {
        eprint!("{message}");
    }
}

async fn native_login(
    env: &noko_tool_kit::EnvMap,
    profile: Option<&ProfileName>,
    dir: &Path,
    no_browser: bool,
    cancel: CancellationToken,
) -> Result<(), ()> {
    use noko_clock::Clock;
    use noko_google_auth::{
        SecretString,
        callback::{CallbackResult, CallbackServer},
        client_config::{OAuthClientConfig, ValidatedRedirectUri, validate_full_client},
    };
    use noko_oauth::{
        BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner, generate_pkce_os,
        generate_state_os,
    };
    use noko_plugin_gocr_cli::zeroize::Zeroizing;
    let storage = FsafePrivateStorage::default();
    let source = env::oauth_client_source(env, GoogleProduct::Ocr, profile)
        .map_err(|_| ())?
        .ok_or(())?;
    let bytes = match source {
        ClientSource::Json(value) => value.as_bytes().to_vec(),
        ClientSource::Path(path) => storage.read(Path::new(path)).map_err(|_| ())?,
    };
    let config = validate_full_client(&bytes).map_err(|_| ())?;
    let (id, secret, auth_uri, redirects) = match config {
        OAuthClientConfig::Installed {
            client_id,
            auth_uri,
            redirects,
            ..
        } => (client_id, SecretString::new(""), auth_uri, redirects),
        OAuthClientConfig::Web {
            client_id,
            client_secret,
            auth_uri,
            redirects,
            ..
        } => (client_id, client_secret, auth_uri, redirects),
    };
    let redirect = redirects
        .into_iter()
        .find_map(|entry| match entry {
            ValidatedRedirectUri::HttpLoopback(url) if url.port().is_some() => Some(url),
            _ => None,
        })
        .ok_or(())?;
    let host = redirect
        .host_str()
        .ok_or(())?
        .trim_matches(['[', ']'])
        .to_owned();
    let state = generate_state_os().map_err(|_| ())?;
    let (verifier, challenge) = generate_pkce_os(32).map_err(|_| ())?;
    let server = CallbackServer::bind(
        host,
        redirect.port().ok_or(())?,
        redirect.path().to_owned(),
        state.expose_secret().to_owned(),
    )
    .await
    .map_err(|_| ())?;
    let scope = "https://www.googleapis.com/auth/cloud-platform";
    let mut url = auth_uri;
    url.query_pairs_mut()
        .append_pair("client_id", &id)
        .append_pair("redirect_uri", redirect.as_str())
        .append_pair("response_type", "code")
        .append_pair("scope", scope)
        .append_pair("access_type", "offline")
        .append_pair("state", state.expose_secret())
        .append_pair("code_challenge", &challenge.0)
        .append_pair("code_challenge_method", "S256");
    PlatformBrowserOpener {
        spawner: TokioProcessSpawner,
        clock: Box::new(noko_clock::SystemClock),
    }
    .present(
        url.as_str(),
        env,
        no_browser,
        &mut AuthProgress,
        cancel.clone(),
    )
    .await
    .map_err(|_| ())?;
    let code = match server
        .accept(
            &noko_clock::SystemClock,
            std::time::Duration::from_secs(300),
            cancel.clone(),
        )
        .await
        .map_err(|_| ())?
    {
        CallbackResult::Code(code) => SecretString::new(code),
        CallbackResult::Error(_) => return Err(()),
    };
    let response = noko_google_auth::OAuthClient::default()
        .exchange_code(
            &id,
            &secret,
            &code,
            redirect.as_str(),
            &verifier.0,
            cancel.clone(),
        )
        .await
        .map_err(|_| ())?;
    if response
        .scope
        .as_deref()
        .is_some_and(|granted| granted.split_whitespace().collect::<Vec<_>>() != [scope])
    {
        return Err(());
    }
    let refresh = response.refresh_token.ok_or(())?;
    let lifetime = response.expires_in.filter(|value| *value > 0).ok_or(())?;
    let expires_at = (noko_clock::SystemClock.now().timestamp().max(0) as u64)
        .checked_add(lifetime)
        .ok_or(())?;
    let data = Zeroizing::new(serde_json::to_vec(&serde_json::json!({"access_token":response.access_token.expose_secret(),"refresh_token":refresh.expose_secret(),"expires_at":expires_at})).map_err(|_| ())?);
    let path = dir.join("token.json");
    let guard = storage.lock_refresh(&path, cancel).await.map_err(|_| ())?;
    guard.write(&data).map_err(|_| ())?;
    match storage.delete(&dir.join("token.revoked")) {
        Ok(()) | Err(noko_google_auth::storage::StorageError::NotFound) => Ok(()),
        Err(_) => Err(()),
    }
}

#[cfg(test)]
#[path = "workflow_tests.rs"]
mod workflow_option_tests;
