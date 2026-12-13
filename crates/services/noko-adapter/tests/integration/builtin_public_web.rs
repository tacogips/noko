use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_adapter::workflow_plugin::{
    BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter, public_web::PublicWebBuiltinWorkflow,
};
use noko_clock::FakeClock;
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_publicweb::{
    browser::{
        BrowserBridge, BrowserError, BrowserPage, GuardedFetch, Mediator, UnavailableBridge,
    },
    dns::ResolveError,
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse},
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    PluginExecutor, PluginResolver,
};
use noko_workflow::{
    model::{PluginId, WorkflowId},
    plugin::AuthorizedPluginTarget,
};
use serde_json::{Value, json};
use std::{
    fmt::Write as _,
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

const CONTENT: &[u8] = br#"<html><title>Page</title><body>Content {{literal}}</body></html>"#;
const HEAD_AND_BODY: &[u8] = br#"<html><head><title>Public title</title><meta property="og:title" content="Metadata title"><meta name="description" content="Public lead"><meta name="datePublished" content="2025-04-10"><link rel="canonical" href="/preferred"></head><body><article>Do not acquire this body.</article><a href="/unacquired">Do not acquire this link.</a></body></html>"#;

#[derive(Default)]
struct Fake(AtomicUsize);
impl GuardedFetch for Fake {
    fn fetch<'a>(
        &'a self,
        url: &'a str,
        options: &'a FetchOptions<'a>,
        _: &'a CancellationToken,
        _: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            let mut response = FetchResponse {
                status: 200,
                url: "https://example.test/final".into(),
                headers: Default::default(),
                body: CONTENT.to_vec(),
            };
            match url {
                "https://example.test/blocked-dns" => {
                    return Err(FetchError::Resolve(ResolveError::BlockedDestination));
                }
                "https://example.test/status" => return Err(FetchError::Status(429)),
                "https://example.test/unexpected-status" => response.status = 503,
                "https://example.test/timeout" => return std::future::pending().await,
                "https://example.test/cancelled" => return Err(FetchError::Cancelled),
                "https://example.test/connection" => return Err(FetchError::Connect),
                "https://example.test/metadata" => response.body = HEAD_AND_BODY.to_vec(),
                "https://example.test/links" => response.body = links_document().into_bytes(),
                _ => {}
            }
            if options.allowed_url_pattern == Some("blocked") {
                return Err(FetchError::PatternMismatch);
            }
            if options.if_none_match == Some("tag") {
                response.status = 304;
                response
                    .headers
                    .insert("etag", "\"fixture\"".parse().unwrap());
                response
                    .headers
                    .insert("set-cookie", "fixture=discard".parse().unwrap());
                // The output boundary must suppress even an inconsistent injected body.
                response.body = b"must not appear in the result".to_vec();
            }
            Ok(response)
        })
    }
}

fn links_document() -> String {
    let mut html = String::from("<body><nav>Outside the article.</nav>");
    for n in 0..80 {
        write!(html, "<a href='/ignore/{n}'>Unselected link</a>").unwrap();
    }
    html.push_str("<article>");
    html.push_str(&"Visible article text. ".repeat(8));
    html.push_str("<span hidden>Hidden content.</span>");
    html.push_str("<a style='display: none !important' href='/article/hidden'>Hidden link.</a>");
    html.push_str("<a href='https://other.test/article/external'>Cross-origin link.</a>");
    html.push_str("<a href='/article/one'>Selected link.</a><a href='/article/one'>Duplicate.</a>");
    html.push_str("</article></body>");
    html
}

struct Ports;
impl BuiltinWorkflow for Ports {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected fallback".into())) })
    }
}
impl WorkflowCommand for Ports {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        Err(AdapterError("unused".into()))
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        Err(AdapterError("unused".into()))
    }
}

async fn execute(fetcher: &Fake, config: Value, ceiling: Duration) -> Result<Value, AdapterError> {
    execute_with_browser(fetcher, &UnavailableBridge, config, ceiling).await
}

async fn execute_with_browser<B: BrowserBridge + Sync>(
    fetcher: &Fake,
    browser: &B,
    config: Value,
    ceiling: Duration,
) -> Result<Value, AdapterError> {
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
    let registry = PluginInvocationRegistry::new();
    let host = PluginLaunchHost {
        app_root: "/unused".into(),
        owner_home: "/unused".into(),
        worker_executable: "/unused".into(),
        api_url: None,
        build_runtime_parent: None,
        build_tools: Default::default(),
    };
    let fixed = chrono::DateTime::parse_from_rfc3339("2025-04-11T12:34:56Z")
        .unwrap()
        .to_utc();
    let clock = FakeClock::new(fixed);
    let builtin = PublicWebBuiltinWorkflow {
        fetcher,
        browser,
        fallback: &Ports,
        clock: &clock,
        timeout_ceiling: ceiling,
    };
    let adapter = WorkflowPluginAdapter {
        stores: &[],
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &[],
        commands: &Ports,
        builtins: &builtin,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(30),
    };
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/public-web").unwrap(),
    };
    adapter.resolve(&target).unwrap();
    let workflow = WorkflowId::new("test").unwrap();
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    adapter
        .execute_for_workflow(
            &target,
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: config.as_object(),
            },
            &workflow,
        )
        .await
        .map(|result| result.output)
}

const CEILING: Duration = Duration::from_secs(30);

#[tokio::test]
async fn page_and_parse_share_projection_without_rendering_acquired_data() {
    let fetcher = Fake::default();
    let parsed = execute(
        &fetcher,
        json!({
            "action": "parse", "url": "https://example.test/final",
            "bodyBase64": STANDARD.encode(CONTENT),
        }),
        CEILING,
    )
    .await
    .unwrap();
    assert_eq!(fetcher.0.load(Ordering::SeqCst), 0);
    let page = execute(
        &fetcher,
        json!({
            "url": "https://example.test/", "options": {"mode": "http"}, "includeRaw": true,
        }),
        CEILING,
    )
    .await
    .unwrap();
    assert_eq!(page["url"], "https://example.test/final");
    assert_eq!(page["title"], "Page");
    assert_eq!(page["text"], "Content {{literal}}");
    assert_eq!(page["fetched_at"], "2025-04-11T12:34:56Z");
    assert_eq!(
        STANDARD
            .decode(page["raw_body_base64"].as_str().unwrap())
            .unwrap(),
        CONTENT
    );
    let mut without_raw = page;
    without_raw
        .as_object_mut()
        .unwrap()
        .remove("raw_body_base64");
    assert_eq!(without_raw, parsed);
    assert_eq!(fetcher.0.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn head_only_browser_mode_stays_http_and_omits_article_data() {
    let fetcher = Fake::default();
    let result = execute(
        &fetcher,
        json!({
            "url": "https://example.test/metadata", "options": {"mode": "browser"},
            "metadataOnly": true,
        }),
        CEILING,
    )
    .await
    .unwrap();
    assert_eq!(result["method"], "http");
    assert_eq!(result["title"], "Metadata title");
    assert_eq!(result["text"], "Public lead");
    assert_eq!(result["links"], json!([]));
    assert_eq!(result["canonical"], "/preferred");
    assert_eq!(result["published_at"], "2025-04-10");
    assert_eq!(result["content_scope"], "public-headline-and-lead");
    assert!(result.get("raw_body_base64").is_none());
    assert_eq!(fetcher.0.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn link_filter_applies_before_budget_and_requires_same_origin() {
    let fetcher = Fake::default();
    let result = execute(
        &fetcher,
        json!({
            "url": "https://example.test/links", "options": {"mode": "http"},
            "linkPattern": "^/article/",
        }),
        CEILING,
    )
    .await
    .unwrap();
    assert_eq!(result["links"], json!(["https://example.test/article/one"]));
    let article = result["text"].as_str().unwrap();
    assert!(article.starts_with("Visible article text."));
    assert!(!article.contains("Outside the article."));
    assert!(!article.contains("Hidden"));
    assert!(
        execute(
            &fetcher,
            json!({"url": "https://example.test/links", "linkPattern": "["}),
            CEILING,
        )
        .await
        .is_err()
    );
    assert_eq!(fetcher.0.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn response_result_is_typed_sanitized_and_distinguishes_cancellation() {
    let fetcher = Fake::default();
    let result = execute(
        &fetcher,
        json!({
            "action": "response", "url": "https://example.test/", "failureMode": "result",
            "headers": {"If-None-Match": "tag"},
        }),
        CEILING,
    )
    .await
    .unwrap();
    assert_eq!(
        result,
        json!({"ok":true, "status":304, "headers":{"etag":"\"fixture\""},
            "url":"https://example.test/final", "bodyBase64":"", "notModified":true})
    );

    for (url, extra, reason) in [
        ("https://127.0.0.1/", json!({}), "blocked-destination"),
        (
            "http://example.test/",
            json!({}),
            "invalid-input-or-document",
        ),
        (
            "https://example.test/blocked-dns",
            json!({}),
            "blocked-destination",
        ),
        ("https://example.test/status", json!({}), "http-429"),
        (
            "https://example.test/unexpected-status",
            json!({}),
            "http-503",
        ),
        (
            "https://example.test/connection",
            json!({}),
            "transport-or-browser",
        ),
        (
            "https://example.test/",
            json!({"allowedURLPattern": "blocked"}),
            "url-policy",
        ),
        (
            "https://example.test/",
            json!({"maximumBytes": 2}),
            "response-budget",
        ),
        (
            "https://example.test/",
            json!({"headers": {"Cookie": "forbidden"}}),
            "invalid-input-or-document",
        ),
    ] {
        let mut cfg = json!({"action":"response", "url":url, "failureMode":"result"});
        cfg.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        let result = execute(&fetcher, cfg, CEILING).await.unwrap();
        assert_eq!(result, json!({"ok": false, "failure": reason}));
    }
    let cancelled = execute(
        &fetcher,
        json!({"action":"response", "url":"https://example.test/cancelled", "failureMode":"result"}),
        CEILING,
    )
    .await
    .unwrap_err();
    assert!(cancelled.0.contains("cancelled"));
    assert_eq!(fetcher.0.load(Ordering::SeqCst), 8);
}

#[tokio::test(start_paused = true)]
async fn authored_page_and_response_timing_honor_host_ceiling() {
    let fetcher = Fake::default();
    let small = Duration::from_millis(15);
    let response = execute(
        &fetcher,
        json!({"action":"response", "url":"https://example.test/timeout", "failureMode":"result"}),
        small,
    )
    .await
    .unwrap();
    assert_eq!(response, json!({"ok": false, "failure":"deadline"}));
    let page = execute(
        &fetcher,
        json!({"url":"https://example.test/timeout", "options":{"mode":"http", "timeoutMs":1000}}),
        small,
    )
    .await
    .unwrap_err();
    assert!(page.0.contains("deadline"));
    assert!(
        execute(
            &fetcher,
            json!({"url":"https://example.test/", "options":{"timeoutMs":999}}),
            CEILING,
        )
        .await
        .is_err()
    );
    assert_eq!(fetcher.0.load(Ordering::SeqCst), 2);
}

struct SyntheticBrowser(AtomicUsize);
impl BrowserBridge for SyntheticBrowser {
    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        _: &'a str,
        _: Duration,
        _: usize,
        _: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>> {
        Box::pin(async { Err(BrowserError::Unavailable) })
    }
    fn render_page<'a, F: GuardedFetch + Sync>(
        &'a self,
        _: &'a str,
        _: Duration,
        _: usize,
        _: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<BrowserPage, BrowserError>> + Send + 'a>> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            Ok(BrowserPage {
                url: "https://example.test/final".into(),
                title: "Rendered".into(),
                text: "Rendered body".into(),
                links: vec![
                    "/article/one".into(),
                    "javascript:alert(1)".into(),
                    "/article/one".into(),
                    "https://other.test/article/two".into(),
                ],
                published_at: Some("2025-01-01".into()),
            })
        })
    }
}

#[tokio::test]
async fn authorized_browser_and_auto_project_synthetic_results() {
    let fetcher = Fake::default();
    let browser = SyntheticBrowser(AtomicUsize::new(0));
    for (url, mode) in [
        ("https://example.test/", "browser"),
        ("https://example.test/", "auto"),
        ("https://example.test/connection", "auto"),
    ] {
        let result = execute_with_browser(
            &fetcher,
            &browser,
            json!({"url": url, "options": {"mode": mode}, "linkPattern": "^/article/"}),
            CEILING,
        )
        .await
        .unwrap();
        assert_eq!(result["method"], "browser");
        assert_eq!(result["title"], "Rendered");
        assert_eq!(result["published_at"], "2025-01-01");
        assert_eq!(result["links"], json!(["https://example.test/article/one"]));
        assert_eq!(result["fetched_at"], "2025-04-11T12:34:56Z");
    }
    assert_eq!(browser.0.load(Ordering::SeqCst), 3);
    for url in [
        "https://127.0.0.1/",
        "https://example.test/blocked-dns",
        "http://example.test/",
    ] {
        assert!(
            execute_with_browser(&fetcher, &browser, json!({"url":url}), CEILING)
                .await
                .is_err()
        );
    }
    let raw = execute_with_browser(
        &fetcher,
        &browser,
        json!({"url":"https://example.test/", "includeRaw": true}),
        CEILING,
    )
    .await
    .unwrap();
    assert_eq!(raw["method"], "http");
    let metadata = execute_with_browser(&fetcher, &browser, json!({"url":"https://example.test/metadata", "metadataOnly": true, "options":{"mode":"browser"}}), CEILING).await.unwrap();
    assert_eq!(metadata["method"], "http");
    assert_eq!(browser.0.load(Ordering::SeqCst), 3);
}
