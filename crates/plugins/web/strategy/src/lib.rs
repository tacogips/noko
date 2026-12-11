#![forbid(unsafe_code)]
//! Safe strategy extraction and item normalization primitives.

mod css;
mod feed;

use chrono::{DateTime, Utc};
use serde_json::Value;
use std::collections::HashSet;
use url::Url;

/// An invalid or unsupported extraction input.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum StrategyError {
    #[error("DTD and entity declarations are forbidden")]
    ForbiddenXmlDeclaration,
    #[error("input exceeds the configured size limit")]
    InputTooLarge,
    #[error("invalid CSS selector")]
    InvalidSelector,
    #[error("invalid feed")]
    InvalidFeed,
    #[error("invalid JSON path")]
    InvalidJsonPath,
    #[error("invalid URL")]
    InvalidUrl,
    #[error("invalid date")]
    InvalidDate,
    #[error("LLM extraction failed")]
    LlmFailed,
}

/// Reject DTD and entity declarations before parsing an RSS or Atom document.
pub fn validate_feed_xml(xml: &str) -> Result<(), StrategyError> {
    let upper = xml.to_ascii_uppercase();
    if [
        "<!DOCTYPE",
        "<!ENTITY",
        "<!ELEMENT",
        "<!ATTLIST",
        "<!NOTATION",
    ]
    .iter()
    .any(|marker| upper.contains(marker))
    {
        return Err(StrategyError::ForbiddenXmlDeclaration);
    }
    Ok(())
}

/// Resolve a dotted and indexed path while retaining the original JSON value.
pub fn json_path<'a>(root: &'a Value, path: &str) -> Result<Option<&'a Value>, StrategyError> {
    let path = path.strip_prefix('$').unwrap_or(path);
    let path = path.strip_prefix('.').unwrap_or(path);
    if path.is_empty() {
        return Ok(Some(root));
    }
    let mut current = root;
    for segment in path.split('.') {
        if segment.is_empty() {
            return Err(StrategyError::InvalidJsonPath);
        }
        let key_end = segment.find('[').unwrap_or(segment.len());
        let key = &segment[..key_end];
        if !key.is_empty() {
            let Some(next) = current.get(key) else {
                return Ok(None);
            };
            current = next;
        }
        let mut rest = &segment[key_end..];
        if key.is_empty() && rest.is_empty() {
            return Err(StrategyError::InvalidJsonPath);
        }
        while !rest.is_empty() {
            let Some(inner) = rest.strip_prefix('[') else {
                return Err(StrategyError::InvalidJsonPath);
            };
            let Some(end) = inner.find(']') else {
                return Err(StrategyError::InvalidJsonPath);
            };
            let index: usize = inner[..end]
                .parse()
                .map_err(|_| StrategyError::InvalidJsonPath)?;
            let Some(next) = current.get(index) else {
                return Ok(None);
            };
            current = next;
            rest = &inner[end + 1..];
        }
    }
    Ok(Some(current))
}

/// Resolve a relative link against its source URL.
pub fn resolve_url(base: &str, link: &str) -> Result<String, StrategyError> {
    Url::parse(base)
        .and_then(|url| url.join(link))
        .map(String::from)
        .map_err(|_| StrategyError::InvalidUrl)
}

/// Normalize RFC 3339 or RFC 2822 dates to UTC RFC 3339.
pub fn normalize_date(value: &str) -> Result<String, StrategyError> {
    DateTime::parse_from_rfc3339(value)
        .or_else(|_| DateTime::parse_from_rfc2822(value))
        .map(|date| date.with_timezone(&Utc).to_rfc3339())
        .map_err(|_| StrategyError::InvalidDate)
}

/// A normalized item with a canonical URL and optional RFC 3339 timestamp.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Item {
    pub url: String,
    pub title: String,
    pub published: Option<DateTime<Utc>>,
}

/// Deduplicate URLs and return at most `limit` items, newest first.
pub fn normalize_items(mut items: Vec<Item>, limit: usize) -> Vec<Item> {
    items.sort_by(|a, b| {
        b.published
            .cmp(&a.published)
            .then_with(|| a.url.cmp(&b.url))
            .then_with(|| a.title.cmp(&b.title))
    });
    let mut seen = HashSet::new();
    items.retain(|item| seen.insert(item.url.clone()));
    items.truncate(limit);
    items
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_dtd_and_entities() {
        assert_eq!(
            validate_feed_xml("<!DOCTYPE rss><rss/>"),
            Err(StrategyError::ForbiddenXmlDeclaration)
        );
        assert_eq!(
            validate_feed_xml("<!ENTITY a 'x'>"),
            Err(StrategyError::ForbiddenXmlDeclaration)
        );
        for marker in [
            "<!element a ANY>",
            "<!ATTLIST a b CDATA #IMPLIED>",
            "<!NOTATION n SYSTEM 'x'>",
        ] {
            assert!(validate_feed_xml(marker).is_err(), "{marker}");
        }
        assert!(validate_feed_xml("<rss><channel/></rss>").is_ok());
    }
    #[test]
    fn preserves_large_integer_and_indexes() {
        let v: Value = serde_json::from_str(r#"{"items":[{"id":9007199254740993}]}"#).unwrap();
        assert_eq!(
            json_path(&v, "$.items[0].id").unwrap().unwrap().as_u64(),
            Some(9007199254740993)
        );
        assert_eq!(json_path(&v, "$.items[1]").unwrap(), None);
    }
    #[test]
    fn normalizes_url_and_dates() {
        assert_eq!(
            resolve_url("https://example.com/a/", "../b").unwrap(),
            "https://example.com/b"
        );
        assert_eq!(
            normalize_date("Tue, 01 Jan 2019 00:00:00 +0000").unwrap(),
            "2019-01-01T00:00:00+00:00"
        );
    }
}

/// Injected LLM extractor, keeping strategy execution independent of a provider.
pub trait LlmExtractor {
    /// Extract items from the supplied input.
    fn extract(&self, input: &str) -> Result<Vec<Item>, StrategyError>;
}

/// Bounds the amount of input and output processed in one strategy execution.
#[derive(Debug, Clone, Copy)]
pub struct Executor {
    pub max_input_bytes: usize,
    pub max_items: usize,
}

impl Executor {
    /// Run an injected extractor with input and output bounds.
    pub fn run_llm(
        &self,
        input: &str,
        extractor: &dyn LlmExtractor,
    ) -> Result<Vec<Item>, StrategyError> {
        if input.len() > self.max_input_bytes {
            return Err(StrategyError::InputTooLarge);
        }
        Ok(normalize_items(extractor.extract(input)?, self.max_items))
    }
}

/// Extract RSS or Atom entries, rejecting malformed XML and DTD declarations.
pub fn extract_feed(xml: &str, base: &str, limit: usize) -> Result<Vec<Item>, StrategyError> {
    feed::extract(xml, base, limit)
}

/// Strip tags and script/style content from a fragment for plain-text display.
pub fn strip_html(input: &str) -> String {
    static WITHOUT_SCRIPTS: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| {
            regex::Regex::new(r"(?is)<(script|style)\b[^>]*>.*?</(?:script|style)\s*>")
        });
    static WITHOUT_TAGS: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| regex::Regex::new(r"(?s)<[^>]*>"));
    match (&*WITHOUT_SCRIPTS, &*WITHOUT_TAGS) {
        (Ok(scripts), Ok(tags)) => tags
            .replace_all(&scripts.replace_all(input, " "), " ")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" "),
        _ => String::new(),
    }
}

#[cfg(test)]
mod feed_safety_tests {
    use super::*;
    #[test]
    fn feed_extraction_rejects_malformed_and_dtd() {
        assert_eq!(
            extract_feed("<rss><item></rss>", "https://example.com", 1),
            Err(StrategyError::InvalidFeed)
        );
        assert_eq!(
            extract_feed("<!DOCTYPE rss><rss/>", "https://example.com", 1),
            Err(StrategyError::ForbiddenXmlDeclaration)
        );
    }
    #[test]
    fn extracts_rss_and_atom() {
        let rss =
            "<rss><channel><item><title>A &amp; B</title><link>/a</link></item></channel></rss>";
        let atom =
            "<feed><entry><title><![CDATA[Example]]></title><link href='/b'/></entry></feed>";
        assert_eq!(
            extract_feed(rss, "https://example.com", 2).unwrap()[0].title,
            "A & B"
        );
        assert_eq!(
            extract_feed(atom, "https://example.com", 2).unwrap()[0].url,
            "https://example.com/b"
        );
    }
}

/// Extract text of elements matching a supported CSS selector.
pub fn extract_css(input: &str, query: &str, limit: usize) -> Result<Vec<String>, StrategyError> {
    css::extract(input, query, limit)
}

#[cfg(test)]
mod css_tests {
    use super::*;
    #[test]
    fn matches_combinators_and_attributes() {
        let html = "<main id='content'><div class='card'><a data-kind='news'>First</a></div><a data-kind='news'>Second</a></main>";
        assert_eq!(
            extract_css(html, "main#content > div.card a[data-kind=news]", 10).unwrap(),
            ["First"]
        );
        assert_eq!(
            extract_css(html, "main > a[data-kind]", 10).unwrap(),
            ["Second"]
        );
    }
}
