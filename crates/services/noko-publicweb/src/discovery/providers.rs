//! Fixed provider request construction and untrusted response parsing.
use serde_json::Value;
use url::Url;

/// Discovery providers are fixed by the host, never by a workflow URL.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Provider {
    Bing,
    DuckDuckGo,
    Github,
    HackerNews,
    OpenRouter,
}
impl Provider {
    pub fn name(self) -> &'static str {
        match self {
            Self::Bing => "bing-rss",
            Self::DuckDuckGo => "duckduckgo-html",
            Self::Github => "github-repositories",
            Self::HackerNews => "hn-algolia",
            Self::OpenRouter => "openrouter-exa",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        [
            Self::Bing,
            Self::DuckDuckGo,
            Self::Github,
            Self::HackerNews,
            Self::OpenRouter,
        ]
        .into_iter()
        .find(|p| p.name() == s)
    }
    pub fn scope(self) -> &'static str {
        match self {
            Self::Github => "public-repositories",
            Self::HackerNews => "hn-indexed-stories",
            _ => "public-search-results",
        }
    }
    pub fn url(self, query: &str) -> Option<String> {
        let (base, key, extras): (_, _, &[(&str, &str)]) = match self {
            Self::Bing => (
                "https://www.bing.com/search",
                "q",
                &[("format", "rss"), ("cc", "US"), ("setlang", "en-US")],
            ),
            Self::DuckDuckGo => ("https://html.duckduckgo.com/html/", "q", &[("kl", "us-en")]),
            Self::Github => (
                "https://api.github.com/search/repositories",
                "q",
                &[("per_page", "10")],
            ),
            Self::HackerNews => (
                "https://hn.algolia.com/api/v1/search",
                "query",
                &[("tags", "story"), ("hitsPerPage", "10")],
            ),
            Self::OpenRouter => return None,
        };
        let mut url = Url::parse(base).ok()?;
        {
            let mut pairs = url.query_pairs_mut();
            pairs.append_pair(key, query);
            for (k, v) in extras {
                pairs.append_pair(k, v);
            }
        }
        Some(url.into())
    }
}
#[derive(Debug)]
pub struct Candidate {
    pub url: String,
    pub title: String,
    pub snippet: String,
}
fn candidate(url: &str, title: &str, snippet: &str) -> Candidate {
    Candidate {
        url: url.into(),
        title: title.into(),
        snippet: snippet.into(),
    }
}

/// A provider response exceeded the parser's limits or had an invalid format.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderParseError {
    BodyTooLarge,
    InvalidResponse,
}

impl std::fmt::Display for ProviderParseError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            Self::BodyTooLarge => "discovery provider response exceeds the size limit",
            Self::InvalidResponse => "invalid discovery provider response",
        })
    }
}

impl std::error::Error for ProviderParseError {}

/// Parse bounded provider data without network access.
pub fn parse(provider: Provider, body: &[u8]) -> Result<Vec<Candidate>, ProviderParseError> {
    if body.len() > 500_000 {
        return Err(ProviderParseError::BodyTooLarge);
    }
    if provider == Provider::Bing {
        return Ok(crate::parser::parse_xml(body)
            .map_err(|_| ProviderParseError::InvalidResponse)?
            .entries
            .into_iter()
            .take(30)
            .filter_map(|v| {
                Some(candidate(
                    &v.link?,
                    v.title.as_deref().unwrap_or(""),
                    v.summary.as_deref().unwrap_or(""),
                ))
            })
            .collect());
    }
    if provider == Provider::DuckDuckGo {
        let text = std::str::from_utf8(body).map_err(|_| ProviderParseError::InvalidResponse)?;
        let doc = scraper::Html::parse_document(text);
        let selector = scraper::Selector::parse("a.result__a")
            .map_err(|_| ProviderParseError::InvalidResponse)?;
        return Ok(doc
            .select(&selector)
            .filter(|a| {
                !a.ancestors()
                    .filter_map(scraper::ElementRef::wrap)
                    .any(|e| {
                        matches!(
                            e.value().name(),
                            "script" | "style" | "template" | "noscript"
                        )
                    })
            })
            .take(30)
            .map(|a| {
                let href = a.value().attr("href").unwrap_or("");
                let mut link = href.to_owned();
                if let Ok(base) = Url::parse("https://html.duckduckgo.com/")
                    && let Ok(u) = base.join(href)
                {
                    if matches!(u.host_str(), Some("duckduckgo.com" | "html.duckduckgo.com"))
                        && u.path() == "/l/"
                    {
                        let values: Vec<_> = u
                            .query_pairs()
                            .filter(|(k, _)| k == "uddg")
                            .map(|(_, v)| v.into_owned())
                            .collect();
                        link = if values.len() == 1 {
                            values[0].clone()
                        } else {
                            String::new()
                        };
                    } else if href.starts_with("//") {
                        link = u.into();
                    }
                }
                let title = a
                    .descendants()
                    .filter_map(|node| {
                        if node
                            .ancestors()
                            .filter_map(scraper::ElementRef::wrap)
                            .any(|e| {
                                matches!(
                                    e.value().name(),
                                    "script" | "style" | "template" | "noscript"
                                )
                            })
                        {
                            return None;
                        }
                        node.value().as_text().map(|text| text.text.as_ref())
                    })
                    .collect::<Vec<_>>()
                    .join(" ");
                candidate(&link, &title, "")
            })
            .collect());
    }
    let value: Value =
        serde_json::from_slice(body).map_err(|_| ProviderParseError::InvalidResponse)?;
    let key = if provider == Provider::Github {
        "items"
    } else {
        "hits"
    };
    let items = value
        .get(key)
        .and_then(Value::as_array)
        .ok_or(ProviderParseError::InvalidResponse)?;
    Ok(items
        .iter()
        .take(30)
        .filter_map(|v| {
            if provider == Provider::Github {
                if v.get("private") != Some(&Value::Bool(false)) {
                    return None;
                }
                let description = v.get("description");
                if description.is_some_and(|d| !d.is_null() && !d.is_string()) {
                    return None;
                }
                Some(candidate(
                    v.get("html_url")?.as_str()?,
                    v.get("full_name")?.as_str()?,
                    description.and_then(Value::as_str).unwrap_or(""),
                ))
            } else {
                let id = v.get("objectID").and_then(Value::as_str).unwrap_or("");
                let url = v
                    .get("url")
                    .and_then(Value::as_str)
                    .filter(|v| !v.is_empty())
                    .map(str::to_owned)
                    .unwrap_or_else(|| {
                        if !id.is_empty() && id.bytes().all(|b| b.is_ascii_digit()) {
                            format!("https://news.ycombinator.com/item?id={id}")
                        } else {
                            String::new()
                        }
                    });
                for key in ["title", "story_text"] {
                    if v.get(key).is_some_and(|x| !x.is_null() && !x.is_string()) {
                        return None;
                    }
                }
                Some(candidate(
                    &url,
                    v.get("title").and_then(Value::as_str).unwrap_or(""),
                    v.get("story_text").and_then(Value::as_str).unwrap_or(""),
                ))
            }
        })
        .collect())
}
/// Normalize a candidate without resolving or fetching it.
pub fn destination(raw: &str, blocked: &[&str]) -> Option<String> {
    let mut url = crate::url::parse_destination(raw, blocked).ok()?;
    let host = url.host_str()?.trim_end_matches('.');
    if ["localhost", "metadata.google.internal"].contains(&host)
        || [".local", ".localhost", ".internal"]
            .iter()
            .any(|s| host.ends_with(s))
        || [
            "bing.com",
            "duckduckgo.com",
            "googleadservices.com",
            "doubleclick.net",
        ]
        .iter()
        .any(|s| host == *s || host.ends_with(&format!(".{s}")))
        || host.starts_with("maps.google.")
        || host.starts_with("news.google.")
        || ((host.starts_with("google.") || host.starts_with("www.google."))
            && ["", "/search", "/maps", "/news"].contains(&url.path().trim_end_matches('/')))
    {
        return None;
    }
    let pairs: Vec<(String, String)> = url
        .query_pairs()
        .filter(|(k, _)| {
            let k = k.to_ascii_lowercase();
            !k.starts_with("utm_") && k != "gclid" && k != "fbclid"
        })
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    url.set_query(None);
    if !pairs.is_empty() {
        url.query_pairs_mut().extend_pairs(pairs);
    }
    url.set_fragment(None);
    Some(url.into())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fixed_urls_and_safe_candidates() {
        for provider in [
            Provider::Bing,
            Provider::DuckDuckGo,
            Provider::Github,
            Provider::HackerNews,
        ] {
            let u = provider.url("rust & security").unwrap();
            assert!(u.starts_with("https://"));
            assert!(!u.contains("rust & security"));
        }
        assert!(Provider::OpenRouter.url("query").is_none());
        let blocked = ["x.com", "twitter.com"];
        for url in [
            "https://127.0.0.1/",
            "https://x.com/a",
            "https://intranet.internal/",
            "https://www.google.com/search?q=x",
        ] {
            assert!(destination(url, &blocked).is_none());
        }
        assert_eq!(
            destination("https://example.com/a?utm_source=x&v=1#fragment", &blocked).as_deref(),
            Some("https://example.com/a?v=1")
        );
    }
    #[test]
    fn parse_synthetic_public_sources() {
        let github = br#"{"items":[{"private":false,"html_url":"https://example.com/a","full_name":"owner/repo"},{"private":true,"html_url":"https://example.com/b","full_name":"private/repo"}]}"#;
        assert_eq!(parse(Provider::Github, github).unwrap().len(), 1);
        let hn = br#"{"hits":[{"objectID":"123","title":"Story"}]}"#;
        assert_eq!(
            parse(Provider::HackerNews, hn).unwrap()[0].url,
            "https://news.ycombinator.com/item?id=123"
        );
        let duck = br#"<a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2F">Title</a>"#;
        assert_eq!(
            parse(Provider::DuckDuckGo, duck).unwrap()[0].url,
            "https://example.com/"
        );
        let hidden = br#"<noscript><a class="result__a" href="https://example.com/hidden">Hidden</a></noscript><a class="result__a" href="https://example.com/visible">Visible <style>secret</style> title</a>"#;
        let parsed = parse(Provider::DuckDuckGo, hidden).unwrap();
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].url, "https://example.com/visible");
        assert!(!parsed[0].title.contains("secret"));
        let rss = br#"<?xml version="1.0"?><rss version="2.0"><channel><title>Search</title><link>https://example.com/</link><description>Results</description><item><title>Title</title><link>https://example.com/a</link><description>Summary</description></item></channel></rss>"#;
        assert_eq!(parse(Provider::Bing, rss).unwrap().len(), 1);
        assert!(matches!(
            parse(Provider::Github, &vec![0; 500_001]),
            Err(ProviderParseError::BodyTooLarge)
        ));
        assert!(matches!(
            parse(Provider::Github, br#"{"unexpected":[]}"#),
            Err(ProviderParseError::InvalidResponse)
        ));
    }
}
