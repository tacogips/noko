//! Validate proposed strategies against the content they will actually fetch.
use serde_json::Value;

pub(crate) fn sample(
    rules: &Value,
    source_body: &str,
    source_url: &url::Url,
    limit: usize,
    adapter: &crate::llm::LlmAdapter,
) -> Result<Vec<Value>, String> {
    let target = rules
        .get("feed_url")
        .or_else(|| rules.get("url"))
        .and_then(Value::as_str)
        .unwrap_or(source_url.as_str());
    let target = source_url
        .join(target)
        .map_err(|_| "invalid strategy URL")?;
    if target == *source_url {
        return crate::strategy_extract::extract(
            rules,
            source_body,
            target.as_str(),
            limit,
            Some(adapter),
        );
    }
    let rules = rules.clone();
    let adapter = adapter.clone();
    std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|_| "strategy validation failed")?;
        runtime.block_on(async move {
            let (response, final_url) = noko_plugin_web_scrape::fetch_with_final_url(
                target,
                http::HeaderMap::new(),
                8 * 1024 * 1024,
            )
            .await
            .map_err(|_| "strategy target fetch failed")?;
            if !response.status().is_success() {
                return Err("strategy target fetch failed".to_owned());
            }
            let body = std::str::from_utf8(response.body())
                .map_err(|_| "invalid strategy target encoding")?;
            crate::strategy_extract::extract(
                &rules,
                body,
                final_url.as_str(),
                limit,
                Some(&adapter),
            )
        })
    })
    .join()
    .map_err(|_| "strategy validation failed".to_owned())?
}
