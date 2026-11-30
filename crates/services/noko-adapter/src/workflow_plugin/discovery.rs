//! Host-bound public discovery workflow implementation.
use super::{BuiltinWorkflow, data};
use noko_publicweb::{
    browser::GuardedFetch,
    discovery::providers::{self, Candidate, Provider},
    transport::{FetchBudget, FetchOptions},
    url::{AdmissionError, parse_destination},
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use serde_json::{Map, Value, json};
use std::{collections::HashSet, future::Future, pin::Pin, time::Duration};

/// Trusted authenticated capability; implementations must use fixed-origin Exa transport.
pub trait ExaCapability: Sync {
    fn search<'a>(
        &'a self,
        credential_handle: &'a str,
        query: &'a str,
        max_results: usize,
        timeout: Duration,
        cancellation: &'a tokio_util::sync::CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<Vec<String>, ExaFailure>> + Send + 'a>>;
}
#[derive(Debug, Clone, Copy)]
pub enum ExaFailure {
    CredentialsUnavailable,
    Status(u16),
    Unavailable,
}
/// Credential lookup is a trusted host facility, not workflow configuration.
pub trait DiscoveryCredentials: Sync {
    fn lookup(&self, handle: &str) -> Option<noko_publicweb::discovery::Zeroizing<String>>;
}
/// Fixed-origin Exa implementation backed by trusted host credential handles.
pub struct FixedExa<'a> {
    pub credentials: &'a dyn DiscoveryCredentials,
}
impl ExaCapability for FixedExa<'_> {
    fn search<'a>(
        &'a self,
        handle: &'a str,
        query: &'a str,
        max_results: usize,
        timeout: Duration,
        cancellation: &'a tokio_util::sync::CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<Vec<String>, ExaFailure>> + Send + 'a>> {
        Box::pin(async move {
            let token = self
                .credentials
                .lookup(handle)
                .ok_or(ExaFailure::CredentialsUnavailable)?;
            let request = noko_publicweb::discovery::DiscoveryQuery {
                query: query.to_owned(),
                max_results,
                timeout,
                cancellation: cancellation.clone(),
            };
            noko_publicweb::discovery::discovery_exa(token, request)
                .await
                .map(|result| result.urls)
                .map_err(|error| match error {
                    noko_publicweb::discovery::DiscoveryError::Status(code) => {
                        ExaFailure::Status(code)
                    }
                    _ => ExaFailure::Unavailable,
                })
        })
    }
}
/// Explicit provider grants and execution ceiling are supplied only by the host.
pub struct DiscoveryBuiltinWorkflow<'a, F> {
    pub fetcher: &'a F,
    pub exa: Option<&'a dyn ExaCapability>,
    pub permitted: &'a [Provider],
    pub timeout_ceiling: Duration,
    pub fallback: &'a dyn BuiltinWorkflow,
}
fn invalid() -> AdapterError {
    AdapterError("invalid bounded public discovery configuration".into())
}
struct Options {
    providers: Vec<Provider>,
    variants: Vec<String>,
    target: usize,
    stop: bool,
    blocked: Vec<String>,
    credential: String,
}
fn number(
    c: &Map<String, Value>,
    key: &str,
    default: u64,
    max: u64,
) -> Result<usize, AdapterError> {
    Ok(match c.get(key) {
        None => default,
        Some(v) => v
            .as_u64()
            .filter(|v| (1..=max).contains(v))
            .ok_or_else(invalid)?,
    } as usize)
}
fn boolean(c: &Map<String, Value>, key: &str) -> Result<bool, AdapterError> {
    match c.get(key) {
        None => Ok(false),
        Some(Value::Bool(v)) => Ok(*v),
        _ => Err(invalid()),
    }
}
fn options(c: &Map<String, Value>, permitted: &[Provider]) -> Result<Options, AdapterError> {
    if !c.keys().all(|k| {
        [
            "query",
            "providers",
            "max_providers",
            "max_query_variants",
            "exact_phrase",
            "identifier_fallback",
            "stop_when_sufficient",
            "max_results",
            "limit",
            "blockedHosts",
            "credentialEnvironment",
        ]
        .contains(&k.as_str())
    }) {
        return Err(invalid());
    }
    let q = c.get("query").and_then(Value::as_str).ok_or_else(invalid)?;
    if q.chars().count() > 300 || q.chars().any(|c| (c as u32) < 32) || q.trim().is_empty() {
        return Err(invalid());
    }
    let q = q.trim();
    let defaults = vec![json!("bing-rss"), json!("duckduckgo-html")];
    let raw = match c.get("providers") {
        None => &defaults,
        Some(Value::Array(v)) if (1..=2).contains(&v.len()) => v,
        _ => return Err(invalid()),
    };
    let mut selected = Vec::new();
    for value in raw {
        let p = value
            .as_str()
            .and_then(Provider::parse)
            .ok_or_else(invalid)?;
        if !permitted.contains(&p) {
            return Err(invalid());
        }
        if !selected.contains(&p) {
            selected.push(p);
        }
    }
    selected.truncate(number(c, "max_providers", 2, 2)?);
    let exact = boolean(c, "exact_phrase")?;
    let identifier = boolean(c, "identifier_fallback")?;
    let quoted = format!("\"{}\"", q.replace('"', ""));
    let mut variants = vec![if exact { quoted.clone() } else { q.to_owned() }];
    if number(c, "max_query_variants", 1, 2)? == 2 {
        let word = q
            .split(|c: char| !c.is_ascii_alphanumeric() && c != '_' && c != '-')
            .find(|w| {
                (4..=80).contains(&w.len())
                    && w.as_bytes().first().is_some_and(u8::is_ascii_alphabetic)
                    && w.as_bytes()
                        .windows(2)
                        .any(|x| x[0].is_ascii_lowercase() && x[1].is_ascii_uppercase())
            });
        let alt = if identifier {
            word.unwrap_or(&quoted)
        } else {
            &quoted
        };
        if !variants.iter().any(|v| v == alt) {
            variants.push(alt.to_owned());
        }
    }
    let mut blocked = vec!["x.com".to_owned(), "twitter.com".to_owned()];
    if let Some(v) = c.get("blockedHosts") {
        let values = v.as_array().filter(|v| v.len() <= 20).ok_or_else(invalid)?;
        for v in values {
            let s = v.as_str().ok_or_else(invalid)?;
            if !blocked.iter().any(|b| b == s) {
                blocked.push(s.to_owned());
            }
        }
    }
    let refs: Vec<_> = blocked.iter().map(String::as_str).collect();
    // Admission validates the blocklist before matching the sample destination.
    match parse_destination("https://example.com/", &refs) {
        Ok(_) | Err(AdmissionError::BlockedHost) => {}
        Err(_) => return Err(invalid()),
    }
    let credential = c
        .get("credentialEnvironment")
        .map_or(Some("OPENROUTER_API_KEY"), Value::as_str)
        .filter(|v| ["OPENROUTER_API_KEY", "ART_LATEST_LLM_API_KEY"].contains(v))
        .ok_or_else(invalid)?
        .to_owned();
    Ok(Options {
        providers: selected,
        variants,
        target: number(c, "limit", 5, 10)?.min(number(c, "max_results", 10, 10)?),
        stop: boolean(c, "stop_when_sufficient")?,
        blocked,
        credential,
    })
}
impl<F: GuardedFetch + Sync> BuiltinWorkflow for DiscoveryBuiltinWorkflow<'_, F> {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_authored(id, request, PluginAuthoredContext::default())
    }
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if id != "noko/public-discovery" {
                return self.fallback.execute_authored(id, request, authored).await;
            }
            self.run(request, authored).await
        })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow: &'a noko_workflow::model::WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if id != "noko/public-discovery" {
                return self
                    .fallback
                    .execute_for_workflow(id, request, authored, workflow)
                    .await;
            }
            self.run(request, authored).await
        })
    }
}
impl<F: GuardedFetch + Sync> DiscoveryBuiltinWorkflow<'_, F> {
    async fn run(
        &self,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
    ) -> Result<NodeOutcome, AdapterError> {
        if request.cancel.is_cancelled() {
            return Err(AdapterError("plugin invocation cancelled".into()));
        }
        if authored.version.is_some_and(|v| v != "1") {
            return Err(invalid());
        }
        let config = data::render_config(
            "noko/public-discovery",
            authored.config.ok_or_else(invalid)?,
            &request.input,
        )?;
        if serde_json::to_vec(&config).map_err(|_| invalid())?.len() > 65_536 {
            return Err(invalid());
        }
        let opts = options(&config, self.permitted)?;
        if self.timeout_ceiling.is_zero() {
            return Err(invalid());
        }
        let deadline = tokio::time::Instant::now() + self.timeout_ceiling;
        let hosts: Vec<_> = opts.blocked.iter().map(String::as_str).collect();
        let mut results = Vec::new();
        let mut statuses = Vec::new();
        let mut seen = HashSet::new();
        for provider in &opts.providers {
            for variant in &opts.variants {
                if opts.stop && results.len() >= opts.target {
                    break;
                }
                if request.cancel.is_cancelled() {
                    return Err(AdapterError("plugin invocation cancelled".into()));
                }
                let remaining = deadline
                    .saturating_duration_since(tokio::time::Instant::now())
                    .min(Duration::from_secs(25));
                let mut status = json!({"provider":provider.name(),"status":"ok","accepted":0,"rejected":0,"search_scope":provider.scope()});
                let operation = async {
                    if remaining.is_zero() {
                        return Err(ExaFailure::Unavailable);
                    }
                    if *provider == Provider::OpenRouter {
                        let exa = self.exa.ok_or(ExaFailure::CredentialsUnavailable)?;
                        return exa
                            .search(
                                &opts.credential,
                                variant,
                                opts.target.min(5),
                                remaining,
                                &request.cancel,
                            )
                            .await
                            .map(|urls| {
                                urls.into_iter()
                                    .take(5)
                                    .map(|url| Candidate {
                                        url,
                                        title: String::new(),
                                        snippet: String::new(),
                                    })
                                    .collect()
                            });
                    }
                    let url = provider.url(variant).ok_or(ExaFailure::Unavailable)?;
                    let config = FetchOptions {
                        timeout: remaining,
                        body_limit: 500_000,
                        blocked_hosts: &hosts,
                        ..FetchOptions::default()
                    };
                    let mut budget = FetchBudget {
                        requests_remaining: 1,
                        bytes_remaining: 500_000,
                    };
                    let response = self
                        .fetcher
                        .fetch(&url, &config, &request.cancel, &mut budget)
                        .await
                        .map_err(|e| match e {
                            noko_publicweb::transport::FetchError::Status(code) => {
                                ExaFailure::Status(code)
                            }
                            _ => ExaFailure::Unavailable,
                        })?;
                    if response.status != 200 {
                        return Err(ExaFailure::Status(response.status));
                    }
                    providers::parse(*provider, &response.body).map_err(|_| ExaFailure::Unavailable)
                };
                let found = tokio::select! { biased; () = request.cancel.cancelled() => return Err(AdapterError("plugin invocation cancelled".into())), result = tokio::time::timeout(remaining, operation) => result.unwrap_or(Err(ExaFailure::Unavailable)) };
                let mut stop_provider = false;
                match found {
                    Ok(found) => {
                        if found.is_empty() {
                            status["status"] = json!("no-recognized-results");
                        }
                        let mut accepted = 0;
                        let mut rejected = 0;
                        for item in found.into_iter().take(30) {
                            if let Some(url) = providers::destination(&item.url, &hosts) {
                                if seen.insert(url.clone()) {
                                    let compact = |s: &str, max: usize| {
                                        s.split_whitespace()
                                            .collect::<Vec<_>>()
                                            .join(" ")
                                            .chars()
                                            .take(max)
                                            .collect::<String>()
                                    };
                                    results.push(json!({"url":url,"title":compact(&item.title,500),"snippet":compact(&item.snippet,1500),"provider":provider.name(),"content_scope":"search-discovery-only"}));
                                    accepted += 1;
                                }
                            } else {
                                rejected += 1;
                            }
                        }
                        status["accepted"] = json!(accepted);
                        status["rejected"] = json!(rejected);
                    }
                    Err(e) => {
                        status["status"] =
                            json!(if matches!(e, ExaFailure::CredentialsUnavailable) {
                                "credentials-unavailable"
                            } else {
                                "provider-unavailable"
                            });
                        if let ExaFailure::Status(code) = e
                            && (100..=599).contains(&code)
                        {
                            status["http_status"] = json!(code);
                            stop_provider = [401, 403, 429].contains(&code);
                        }
                    }
                }
                statuses.push(status);
                if stop_provider {
                    break;
                }
            }
        }
        results.truncate(opts.target);
        let output = json!({"results":results,"providers":statuses,"request_budget":opts.providers.len()*opts.variants.len(),"content_scope":"search-discovery-only"});
        if serde_json::to_vec(&output).map_err(|_| invalid())?.len() > 256_000 {
            return Err(invalid());
        }
        Ok(NodeOutcome { output })
    }
}
