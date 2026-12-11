//! Preserve feed discovery when no LLM provider is configured.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn learn_feed_with_fetch(
    source: &str,
    path: &std::path::Path,
    limit: usize,
    hints: Option<String>,
    schema: Option<serde_json::Value>,
    text: &str,
    final_url: url::Url,
    fetch: impl AsyncFn(
        url::Url,
    ) -> Result<
        (http::Response<Vec<u8>>, url::Url),
        Box<dyn std::error::Error + Send + Sync>,
    >,
) -> Result<serde_json::Value, String> {
    let mut feed_url = final_url.clone();
    let mut parsed = noko_plugin_web_strategy::extract_feed(text, final_url.as_str(), limit);
    if parsed.is_err() {
        let candidates = noko_plugin_web_learn::discover_feeds(final_url.as_str(), text)
            .map_err(|_| "feed discovery failed")?;
        let mut found = None;
        for candidate in candidates.into_iter().take(10) {
            let result = fetch(candidate).await;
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
    let mut rules = serde_json::json!({"kind":"feed", "source_url":source, "feed_url":feed_url.as_str(), "hints":hints, "schema":schema});
    rules.sort_all_objects();
    super::prepare_store(path)?;
    let mut store = noko_plugin_web_store::StrategyStore::open(path).map_err(|e| e.to_string())?;
    let version = store
        .save(source, &rules.to_string())
        .map_err(|e| e.to_string())?;
    Ok(
        serde_json::json!({"name":source, "version":version, "strategy":rules, "sample_count":count}),
    )
}

/// Discover bounded sitemap evidence. The supplied production fetcher applies the
/// same public-address and redirect checks as ordinary Web scraping.
pub(crate) async fn sitemap_prompt_with_fetch(
    base: &url::Url,
    fetch: impl AsyncFn(
        url::Url,
    ) -> Result<
        (http::Response<Vec<u8>>, url::Url),
        Box<dyn std::error::Error + Send + Sync>,
    >,
) -> String {
    use std::collections::{HashSet, VecDeque};

    const MAX_DOCUMENTS: usize = 10;
    const MAX_TEXT: usize = 16_000;
    let mut queue = VecDeque::new();
    if let Ok(robots) = base.join("/robots.txt")
        && let Ok((response, target)) = fetch(robots).await
        && response.status().is_success()
        && let Ok(body) = std::str::from_utf8(response.body())
    {
        for line in body.chars().take(MAX_TEXT).collect::<String>().lines() {
            if let Some((key, value)) = line.split_once(':')
                && key.trim().eq_ignore_ascii_case("sitemap")
                && let Ok(url) = target.join(value.trim())
                && matches!(url.scheme(), "http" | "https")
                && url.username().is_empty()
                && url.password().is_none()
            {
                queue.push_back(url);
                if queue.len() == MAX_DOCUMENTS {
                    break;
                }
            }
        }
    }
    if let Ok(url) = base.join("/sitemap.xml") {
        queue.push_back(url);
    }
    static LOC: std::sync::LazyLock<regex::Regex> = std::sync::LazyLock::new(|| {
        regex::Regex::new(r"(?is)<loc\s*>([^<]{1,2048})</loc\s*>").expect("static sitemap regex")
    });
    let loc = &*LOC;
    let mut seen = HashSet::new();
    let mut evidence = String::new();
    while let Some(url) = queue.pop_front() {
        if seen.len() >= MAX_DOCUMENTS || evidence.chars().count() >= MAX_TEXT {
            break;
        }
        if !seen.insert(url.clone()) {
            continue;
        }
        let Ok((response, target)) = fetch(url).await else {
            continue;
        };
        if !response.status().is_success() {
            continue;
        }
        let Ok(body) = std::str::from_utf8(response.body()) else {
            continue;
        };
        let bounded: String = body.chars().take(MAX_TEXT).collect();
        if bounded.to_ascii_lowercase().contains("<sitemapindex") {
            for capture in loc.captures_iter(&bounded).take(MAX_DOCUMENTS) {
                if let Ok(child) = target.join(capture[1].trim())
                    && matches!(child.scheme(), "http" | "https")
                    && child.username().is_empty()
                    && child.password().is_none()
                    && queue.len() < MAX_DOCUMENTS
                {
                    queue.push_back(child);
                }
            }
        }
        let remaining = MAX_TEXT.saturating_sub(evidence.chars().count());
        evidence.extend(bounded.chars().take(remaining));
    }
    evidence
}

/// Describe discovered feeds in their original order for the model prompt.
pub(crate) fn feed_prompt_candidates(base: &url::Url, text: &str) -> Result<String, String> {
    let feeds = noko_plugin_web_learn::discover_feeds(base.as_str(), text)
        .map_err(|_| "feed discovery failed")?;
    Ok(feeds
        .iter()
        .map(url::Url::as_str)
        .collect::<Vec<_>>()
        .join(", "))
}

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn stored_feed_rules_have_sorted_keys() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory
            .path()
            .canonicalize()
            .unwrap()
            .join("strategies.db");
        let feed = r#"<rss version="2.0"><channel><title>t</title><link>https://example.test/</link><description>d</description><item><title>i</title><link>https://example.test/i</link></item></channel></rss>"#;
        super::learn_feed_with_fetch(
            "source",
            &path,
            5,
            None,
            Some(serde_json::json!({"type": "object", "additionalProperties": true})),
            feed,
            url::Url::parse("https://example.test/feed").unwrap(),
            async |_| Err("no fetch expected".into()),
        )
        .await
        .unwrap();
        let store = noko_plugin_web_store::StrategyStore::open(&path).unwrap();
        assert_eq!(
            store.get("source").unwrap().unwrap().rules,
            r#"{"feed_url":"https://example.test/feed","hints":null,"kind":"feed","schema":{"additionalProperties":true,"type":"object"},"source_url":"source"}"#
        );
    }

    #[tokio::test]
    async fn feed_candidates_are_fetched_in_document_order() {
        use noko_plugin_web_core::{ssrf::ExecContext, transport::send_standalone};
        use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};

        let server = MockServer::start().await;
        for route in ["/first", "/second"] {
            Mock::given(path(route))
                .respond_with(ResponseTemplate::new(200).set_body_string("not a feed"))
                .expect(1)
                .mount(&server)
                .await;
        }
        let source = url::Url::parse(&server.uri()).unwrap();
        let html = "<link rel='alternate' type='application/rss+xml' href='/first'><link rel='alternate' type='application/atom+xml' href='/second'>";
        let directory = tempfile::tempdir().unwrap();
        let result = super::learn_feed_with_fetch(
            source.as_str(),
            &directory.path().join("strategies.db"),
            5,
            None,
            None,
            html,
            source.clone(),
            |url| async move {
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
                Ok((response, url))
            },
        )
        .await;
        assert_eq!(result.unwrap_err(), "no valid feed found");
        let requests = server.received_requests().await.unwrap();
        assert_eq!(
            requests.iter().map(|r| r.url.path()).collect::<Vec<_>>(),
            ["/first", "/second"]
        );
    }

    #[tokio::test]
    async fn sitemap_is_requested_after_feed_candidates() {
        use noko_plugin_web_core::{ssrf::ExecContext, transport::send_standalone};
        use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};

        let server = MockServer::start().await;
        Mock::given(path("/feed"))
            .respond_with(ResponseTemplate::new(200).set_body_string("not a feed"))
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/sitemap.xml"))
            .respond_with(ResponseTemplate::new(200).set_body_string(
                "<urlset><url><loc>https://example.test/item</loc></url></urlset>",
            ))
            .expect(1)
            .mount(&server)
            .await;
        let source = url::Url::parse(&server.uri()).unwrap();
        let html = "<link rel='alternate' type='application/rss+xml' href='/feed'>";
        let directory = tempfile::tempdir().unwrap();
        let fetch = |url: url::Url| async move {
            let response = send_standalone(
                &url,
                http::Request::new(bytes::Bytes::new()),
                1024 * 1024,
                ExecContext::StandaloneCli {
                    allow_private: true,
                },
                true,
            )
            .await?;
            Ok((response, url))
        };
        assert!(
            super::learn_feed_with_fetch(
                source.as_str(),
                &directory.path().join("strategies.db"),
                5,
                None,
                None,
                html,
                source.clone(),
                fetch
            )
            .await
            .is_err()
        );
        let sitemap = super::sitemap_prompt_with_fetch(&source, fetch).await;
        assert!(sitemap.contains("https://example.test/item"));
        let requests = server.received_requests().await.unwrap();
        assert_eq!(
            requests.iter().map(|r| r.url.path()).collect::<Vec<_>>(),
            ["/feed", "/robots.txt", "/sitemap.xml"]
        );
    }

    #[tokio::test]
    async fn robots_sitemap_index_is_expanded_with_bounded_cycle() {
        use noko_plugin_web_core::{ssrf::ExecContext, transport::send_standalone};
        use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};

        let server = MockServer::start().await;
        for (route, body) in [
            ("/robots.txt", "Sitemap: /index.xml\n"),
            (
                "/index.xml",
                "<sitemapindex><sitemap><loc>/child.xml</loc></sitemap><sitemap><loc>/index.xml</loc></sitemap></sitemapindex>",
            ),
            ("/sitemap.xml", "<urlset/>"),
            (
                "/child.xml",
                "<urlset><url><loc>https://example.test/article</loc></url></urlset>",
            ),
        ] {
            Mock::given(path(route))
                .respond_with(ResponseTemplate::new(200).set_body_string(body))
                .expect(1)
                .mount(&server)
                .await;
        }
        let source = url::Url::parse(&server.uri()).unwrap();
        let evidence = super::sitemap_prompt_with_fetch(&source, |url| async move {
            let response = send_standalone(
                &url,
                http::Request::new(bytes::Bytes::new()),
                1024 * 1024,
                ExecContext::StandaloneCli {
                    allow_private: true,
                },
                true,
            )
            .await?;
            Ok((response, url))
        })
        .await;
        assert!(evidence.contains("https://example.test/article"));
        let requests = server.received_requests().await.unwrap();
        assert_eq!(
            requests.iter().map(|r| r.url.path()).collect::<Vec<_>>(),
            ["/robots.txt", "/index.xml", "/sitemap.xml", "/child.xml"]
        );
    }

    #[test]
    fn discovery_prompt_keeps_feed_order_and_deduplicates() {
        let base = url::Url::parse("https://example.test/news").unwrap();
        let html = "<link rel='alternate' type='application/rss+xml' href='/first'><link rel='alternate' type='application/atom+xml' href='/second'><link rel='alternate' type='application/rss+xml' href='/first'>";
        assert_eq!(
            super::feed_prompt_candidates(&base, html).unwrap(),
            "https://example.test/first, https://example.test/second"
        );
    }
}
