use noko_adapter::workflow_plugin::{
    BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter, discovery::DiscoveryBuiltinWorkflow,
};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_publicweb::{
    browser::GuardedFetch,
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
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Fake(AtomicUsize);
impl GuardedFetch for Fake {
    fn fetch<'a>(
        &'a self,
        url: &'a str,
        options: &'a FetchOptions<'a>,
        _: &'a CancellationToken,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            assert_eq!(budget.requests_remaining, 1);
            for code in [401, 403, 429] {
                if url.contains(&format!("status{code}")) {
                    return Err(FetchError::Status(code));
                }
            }
            assert_eq!(options.body_limit, 500_000);
            assert!(options.if_none_match.is_none());
            let body: &[u8] = if url.contains("bing.com") {
                br#"<rss version="2.0"><channel><title>Search</title><link>https://example.com/</link><description>Results</description><item><title>result</title><link>https://example.com/bing</link></item></channel></rss>"#
            } else if url.contains("duckduckgo.com") {
                br#"<a class="result__a" href="https://example.com/duck">result</a>"#
            } else if url.contains("algolia.com") {
                br#"{"hits":[{"url":"https://example.com/hn","title":"result"}]}"#
            } else {
                br#"{"items":[{"private":false,"html_url":"https://example.com/a?utm_source=fixture","full_name":"public/repo","description":"snippet"},{"private":false,"html_url":"https://127.0.0.1/","full_name":"bad/repo"}]}"#
            };
            Ok(FetchResponse {
                status: 200,
                url: "https://fixture.test/".into(),
                headers: Default::default(),
                body: body.to_vec(),
            })
        })
    }
}
struct Exa;
impl noko_adapter::workflow_plugin::discovery::ExaCapability for Exa {
    fn search<'a>(
        &'a self,
        _: &'a str,
        _: &'a str,
        _: usize,
        _: Duration,
        _: &'a CancellationToken,
    ) -> Pin<
        Box<
            dyn Future<
                    Output = Result<
                        Vec<String>,
                        noko_adapter::workflow_plugin::discovery::ExaFailure,
                    >,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async { Ok(vec!["https://example.com/exa".into()]) })
    }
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
#[tokio::test]
async fn authorized_discovery_uses_synthetic_guarded_dispatch() {
    use noko_publicweb::discovery::providers::Provider;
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
    let fetcher = Fake(AtomicUsize::new(0));
    let builtin = DiscoveryBuiltinWorkflow {
        fetcher: &fetcher,
        exa: Some(&Exa),
        permitted: &[
            Provider::Github,
            Provider::Bing,
            Provider::DuckDuckGo,
            Provider::HackerNews,
            Provider::OpenRouter,
        ],
        timeout_ceiling: Duration::from_secs(1),
        fallback: &Ports,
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
        timeout: Duration::from_secs(1),
    };
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/public-discovery").unwrap(),
    };
    adapter.resolve(&target).unwrap();
    let workflow = WorkflowId::new("test").unwrap();
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let config = json!({"query":"rust", "providers":["github-repositories"]})
        .as_object()
        .unwrap()
        .clone();
    let output = adapter
        .execute_for_workflow(
            &target,
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: Some(&config),
            },
            &workflow,
        )
        .await
        .unwrap()
        .output;
    assert_eq!(output["results"][0]["url"], "https://example.com/a");
    assert_eq!(output["providers"][0]["accepted"], 1);
    assert_eq!(output["providers"][0]["rejected"], 1);
    assert_eq!(output["request_budget"], 1);
    assert_eq!(fetcher.0.load(Ordering::SeqCst), 1);
    let invalid = json!({"query":"rust", "providers":["unknown"]})
        .as_object()
        .unwrap()
        .clone();
    assert!(
        adapter
            .execute_for_workflow(
                &target,
                &request,
                PluginAuthoredContext {
                    version: Some("1"),
                    config: Some(&invalid)
                },
                &workflow
            )
            .await
            .is_err()
    );
    assert_eq!(fetcher.0.load(Ordering::SeqCst), 1);
    for (provider, expected) in [
        ("bing-rss", "https://example.com/bing"),
        ("duckduckgo-html", "https://example.com/duck"),
        ("hn-algolia", "https://example.com/hn"),
        ("openrouter-exa", "https://example.com/exa"),
    ] {
        let config = json!({"query":"rust", "providers":[provider]})
            .as_object()
            .unwrap()
            .clone();
        let output = adapter
            .execute_for_workflow(
                &target,
                &request,
                PluginAuthoredContext {
                    version: Some("1"),
                    config: Some(&config),
                },
                &workflow,
            )
            .await
            .unwrap()
            .output;
        assert_eq!(output["results"][0]["url"], expected);
        assert_eq!(output["providers"][0]["accepted"], 1);
    }
    assert_eq!(fetcher.0.load(Ordering::SeqCst), 4);
    for code in [401, 403, 429] {
        let before = fetcher.0.load(Ordering::SeqCst);
        let config = json!({"query":format!("status{code}"), "providers":["github-repositories"], "max_query_variants":2}).as_object().unwrap().clone();
        let output = adapter
            .execute_for_workflow(
                &target,
                &request,
                PluginAuthoredContext {
                    version: Some("1"),
                    config: Some(&config),
                },
                &workflow,
            )
            .await
            .unwrap()
            .output;
        assert_eq!(output["providers"].as_array().unwrap().len(), 1);
        assert_eq!(output["providers"][0]["http_status"], code);
        assert_eq!(fetcher.0.load(Ordering::SeqCst), before + 1);
    }
    let before = fetcher.0.load(Ordering::SeqCst);
    for flags in [
        json!({"exact_phrase":"true"}),
        json!({"stop_when_sufficient":1}),
        json!({"identifier_fallback":null}),
        json!({"max_query_variants":3}),
    ] {
        let mut config = json!({"query":"rust", "providers":["github-repositories"]})
            .as_object()
            .unwrap()
            .clone();
        config.extend(flags.as_object().unwrap().clone());
        assert!(
            adapter
                .execute_for_workflow(
                    &target,
                    &request,
                    PluginAuthoredContext {
                        version: Some("1"),
                        config: Some(&config)
                    },
                    &workflow
                )
                .await
                .is_err()
        );
    }
    assert_eq!(fetcher.0.load(Ordering::SeqCst), before);
    let config = json!({"query":"rust", "providers":["github-repositories"], "blockedHosts":["example.com"]}).as_object().unwrap().clone();
    let output = adapter
        .execute_for_workflow(
            &target,
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: Some(&config),
            },
            &workflow,
        )
        .await
        .unwrap()
        .output;
    assert!(output["results"].as_array().unwrap().is_empty());
    assert_eq!(output["providers"][0]["rejected"], 2);
    let before = fetcher.0.load(Ordering::SeqCst);
    let config = json!({"query":"someIdentifier value", "providers":["github-repositories"], "max_query_variants":2, "identifier_fallback":true}).as_object().unwrap().clone();
    let output = adapter
        .execute_for_workflow(
            &target,
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: Some(&config),
            },
            &workflow,
        )
        .await
        .unwrap()
        .output;
    assert_eq!(output["providers"].as_array().unwrap().len(), 2);
    assert_eq!(fetcher.0.load(Ordering::SeqCst), before + 2);
    assert_eq!(
        builtin.execute("other", &request).await.unwrap_err().0,
        "unexpected fallback"
    );
}
