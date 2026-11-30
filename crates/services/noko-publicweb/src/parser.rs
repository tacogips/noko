//! Bounded, offline parsing of public-web feeds and documents.

mod page;
pub use page::{PageLinkPattern, PageProjection, parse_page};

use quick_xml::{Reader, events::Event};
use scraper::{Html, Selector};
use std::collections::BTreeMap;

/// Maximum accepted markup body, in bytes.
pub const MAX_MARKUP_BYTES: usize = 8_000_000;
const MAX_FIELD: usize = 16_384;
const MAX_TEXT: usize = 200_000;
const MAX_ITEMS: usize = 1_000;
const MAX_DEPTH: usize = 128;
const MAX_EVENTS: usize = 200_000;

/// A rejected or unsupported markup document.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ParseError {
    /// The input exceeds the allowed byte limit.
    TooLarge,
    /// The input is not supported, well-formed UTF-8 markup, or exceeds structural limits.
    InvalidMarkup,
    /// The validated XML is not a supported feed.
    InvalidFeed,
}

/// Owned feed data suitable for subsequent reader integration.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WebFeedDocument {
    /// Feed title, if present.
    pub title: Option<String>,
    /// Feed description, if present.
    pub description: Option<String>,
    /// Entries in document order, capped at 1,000.
    pub entries: Vec<WebFeedEntry>,
}

/// Selected owned feed-entry fields.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WebFeedEntry {
    /// Entry identifier.
    pub id: String,
    /// Entry title.
    pub title: Option<String>,
    /// Entry link.
    pub link: Option<String>,
    /// Entry summary.
    pub summary: Option<String>,
    /// Inline content, when present.
    pub content: Option<String>,
    /// Publication date in the feed parser's normalized representation.
    pub published: Option<String>,
}

/// Owned readable document data.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WebDocument {
    /// Readable text with whitespace normalized.
    pub text: String,
    /// Recognized normalized metadata names and values.
    pub metadata: BTreeMap<String, String>,
    /// Publication dates extracted from JSON-LD.
    pub publication_dates: Vec<String>,
}

fn valid_xml_chars(value: &str) -> bool {
    value.chars().all(|c| {
        matches!(c, '\t' | '\n' | '\r') || (c >= ' ' && c != '\u{fffe}' && c != '\u{ffff}')
    })
}

fn input(bytes: &[u8]) -> Result<&str, ParseError> {
    if bytes.len() > MAX_MARKUP_BYTES {
        return Err(ParseError::TooLarge);
    }
    let text = std::str::from_utf8(bytes).map_err(|_| ParseError::InvalidMarkup)?;
    if !valid_xml_chars(text) {
        return Err(ParseError::InvalidMarkup);
    }
    Ok(text.strip_prefix('\u{feff}').unwrap_or(text))
}

fn bounded(value: &str, max: usize) -> String {
    let end = value
        .char_indices()
        .map(|(i, _)| i)
        .take_while(|i| *i < max)
        .last()
        .unwrap_or(0);
    if value.len() <= max {
        value.to_owned()
    } else {
        value[..end].to_owned()
    }
}

fn valid_name(name: &str) -> bool {
    let mut chars = name.chars();
    chars
        .next()
        .is_some_and(|c| c == '_' || c == ':' || c.is_alphabetic())
        && chars.all(|c| c == '_' || c == ':' || c == '-' || c == '.' || c.is_alphanumeric())
}

fn validate_xml(text: &str) -> Result<(), ParseError> {
    let mut reader = Reader::from_str(text);
    reader.config_mut().check_end_names = true;
    reader.config_mut().check_comments = true;
    let mut depth = 0usize;
    let mut roots = 0usize;
    let mut events = 0usize;
    let mut declaration_allowed = true;
    loop {
        events += 1;
        if events > MAX_EVENTS {
            return Err(ParseError::InvalidMarkup);
        }
        match reader.read_event().map_err(|_| ParseError::InvalidMarkup)? {
            Event::Start(tag) | Event::Empty(tag) => {
                let empty =
                    text.as_bytes().get(reader.buffer_position() as usize - 2) == Some(&b'/');
                if !valid_name(tag.name().as_ref()) {
                    return Err(ParseError::InvalidMarkup);
                }
                for attribute in tag.attributes() {
                    let attr = attribute.map_err(|_| ParseError::InvalidMarkup)?;
                    let decoded = quick_xml::escape::unescape(&attr.value)
                        .map_err(|_| ParseError::InvalidMarkup)?;
                    if !valid_name(attr.key.as_ref())
                        || !valid_xml_chars(&decoded)
                        || attr.value.contains('<')
                    {
                        return Err(ParseError::InvalidMarkup);
                    }
                }
                if depth == 0 {
                    roots += 1;
                    if roots > 1 {
                        return Err(ParseError::InvalidMarkup);
                    }
                }
                if !empty {
                    depth += 1;
                    if depth > MAX_DEPTH {
                        return Err(ParseError::InvalidMarkup);
                    }
                }
                declaration_allowed = false;
            }
            Event::End(_) => {
                depth = depth.checked_sub(1).ok_or(ParseError::InvalidMarkup)?;
            }
            Event::Text(value) => {
                if value.contains("]]>") || (depth == 0 && !value.trim().is_empty()) {
                    return Err(ParseError::InvalidMarkup);
                }
                declaration_allowed = false;
            }
            Event::GeneralRef(reference) => {
                if depth == 0 {
                    return Err(ParseError::InvalidMarkup);
                }
                let value = reference.as_ref();
                if !matches!(value, "amp" | "lt" | "gt" | "apos" | "quot") {
                    let c = reference
                        .resolve_char_ref()
                        .map_err(|_| ParseError::InvalidMarkup)?
                        .ok_or(ParseError::InvalidMarkup)?;
                    if !matches!(c, '\t' | '\n' | '\r')
                        && (c < ' ' || c == '\u{fffe}' || c == '\u{ffff}')
                    {
                        return Err(ParseError::InvalidMarkup);
                    }
                }
            }
            Event::Decl(decl) => {
                if !declaration_allowed || depth != 0 || roots != 0 {
                    return Err(ParseError::InvalidMarkup);
                }
                let declaration = quick_xml::events::BytesStart::from_content(decl.as_ref(), 3);
                let mut last = 0;
                for attribute in declaration.attributes() {
                    let attr = attribute.map_err(|_| ParseError::InvalidMarkup)?;
                    let rank = match (attr.key.as_ref(), attr.value.as_ref()) {
                        ("version", "1.0") => 1,
                        ("encoding", value) if value.eq_ignore_ascii_case("utf-8") => 2,
                        ("standalone", "yes" | "no") => 3,
                        _ => return Err(ParseError::InvalidMarkup),
                    };
                    if rank <= last || (last == 0 && rank != 1) {
                        return Err(ParseError::InvalidMarkup);
                    }
                    last = rank;
                }
                if last == 0 {
                    return Err(ParseError::InvalidMarkup);
                }
                declaration_allowed = false;
            }
            Event::DocType(_) => return Err(ParseError::InvalidMarkup),
            Event::CData(_) if depth == 0 => return Err(ParseError::InvalidMarkup),
            Event::Comment(_) | Event::PI(_) | Event::CData(_) => {
                declaration_allowed = false;
            }
            Event::Eof => {
                return if roots == 1 && depth == 0 {
                    Ok(())
                } else {
                    Err(ParseError::InvalidMarkup)
                };
            }
        }
    }
}

/// Validate XML before parsing RSS or Atom; never resolve external resources.
pub fn parse_xml(bytes: &[u8]) -> Result<WebFeedDocument, ParseError> {
    let text = input(bytes)?;
    validate_xml(text)?;
    let feed = feed_rs::parser::parse(text.as_bytes()).map_err(|_| ParseError::InvalidFeed)?;
    Ok(WebFeedDocument {
        title: feed.title.map(|v| bounded(&v.content, MAX_FIELD)),
        description: feed.description.map(|v| bounded(&v.content, MAX_FIELD)),
        entries: feed
            .entries
            .into_iter()
            .take(MAX_ITEMS)
            .map(|entry| WebFeedEntry {
                id: bounded(&entry.id, MAX_FIELD),
                title: entry.title.map(|v| bounded(&v.content, MAX_FIELD)),
                link: entry.links.first().map(|v| bounded(&v.href, MAX_FIELD)),
                summary: entry.summary.map(|v| bounded(&v.content, MAX_FIELD)),
                content: entry
                    .content
                    .and_then(|v| v.body)
                    .map(|v| bounded(&v, MAX_FIELD)),
                published: entry.published.map(|v| bounded(&v.to_string(), MAX_FIELD)),
            })
            .collect(),
    })
}

fn normalized(value: &str, max: usize) -> String {
    bounded(&value.split_whitespace().collect::<Vec<_>>().join(" "), max)
}

fn dates(value: &serde_json::Value, output: &mut Vec<String>, depth: usize) {
    if depth > MAX_DEPTH || output.len() >= 32 {
        return;
    }
    match value {
        serde_json::Value::Object(map) => {
            for (key, value) in map {
                if key.eq_ignore_ascii_case("datePublished")
                    && let Some(date) = value.as_str()
                {
                    let date = normalized(date, MAX_FIELD);
                    if !date.is_empty() && output.len() < 32 {
                        output.push(date);
                    }
                }
                dates(value, output, depth + 1);
            }
        }
        serde_json::Value::Array(values) => {
            for value in values {
                dates(value, output, depth + 1);
            }
        }
        _ => {}
    }
}

/// Parse HTML without executing scripts or loading linked resources.
pub fn parse_html(bytes: &[u8]) -> Result<WebDocument, ParseError> {
    let html = Html::parse_document(input(bytes)?);
    let selector = Selector::parse("body").map_err(|_| ParseError::InvalidMarkup)?;
    let mut text = String::new();
    if let Some(body) = html.select(&selector).next() {
        for node in body.descendants() {
            if text.len() >= MAX_TEXT {
                break;
            }
            if let Some(part) = node.value().as_text() {
                if node.ancestors().any(|n| {
                    n.value().as_element().is_some_and(|e| {
                        matches!(e.name(), "script" | "style" | "noscript" | "template")
                    })
                }) {
                    continue;
                }
                for word in part.split_whitespace() {
                    if !text.is_empty() && text.len() < MAX_TEXT {
                        text.push(' ');
                    }
                    text.push_str(&bounded(word, MAX_TEXT.saturating_sub(text.len())));
                    if text.len() >= MAX_TEXT {
                        break;
                    }
                }
            }
        }
    }
    let metadata = html_metadata(&html, false)?;
    let publication_dates = html_publication_dates(&html)?;
    Ok(WebDocument {
        text,
        metadata,
        publication_dates,
    })
}

fn html_metadata(html: &Html, head_only: bool) -> Result<BTreeMap<String, String>, ParseError> {
    let mut metadata = BTreeMap::new();
    let title = Selector::parse(if head_only { "head title" } else { "title" })
        .map_err(|_| ParseError::InvalidMarkup)?;
    if let Some(element) = html
        .select(&title)
        .find(|element| !head_only || page::visible(element))
    {
        let value = normalized(&element.text().collect::<String>(), MAX_FIELD);
        if !value.is_empty() {
            metadata.insert("title".into(), value);
        }
    }
    let meta = Selector::parse(if head_only { "head meta" } else { "meta" })
        .map_err(|_| ParseError::InvalidMarkup)?;
    for element in html.select(&meta).take(MAX_ITEMS) {
        if head_only && !page::visible(&element) {
            continue;
        }
        let key = element
            .value()
            .attr("property")
            .or_else(|| element.value().attr("name"))
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        if matches!(
            key.as_str(),
            "description"
                | "author"
                | "keywords"
                | "date"
                | "datepublished"
                | "published"
                | "article:published_time"
                | "og:title"
                | "og:description"
                | "og:url"
                | "og:site_name"
                | "twitter:title"
                | "twitter:description"
        ) && let Some(content) = element.value().attr("content")
        {
            metadata
                .entry(key)
                .or_insert_with(|| normalized(content, MAX_FIELD));
        }
    }
    Ok(metadata)
}

fn html_publication_dates(html: &Html) -> Result<Vec<String>, ParseError> {
    let mut publication_dates = Vec::new();
    let scripts = Selector::parse("script[type]").map_err(|_| ParseError::InvalidMarkup)?;
    for script in html.select(&scripts).take(MAX_ITEMS) {
        if script
            .value()
            .attr("type")
            .is_some_and(|t| t.trim().eq_ignore_ascii_case("application/ld+json"))
        {
            let value = script.text().collect::<String>();
            if value.len() <= MAX_TEXT
                && let Ok(json) = serde_json::from_str(&value)
            {
                dates(&json, &mut publication_dates, 0);
            }
        }
    }
    Ok(publication_dates)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rss_and_atom_are_parsed() {
        let rss = br#"<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Feed</title><description>Desc</description><item><guid>one</guid><title>Item</title><link>https://example.test/a</link><description>Summary</description></item></channel></rss>"#;
        let parsed = parse_xml(rss).unwrap();
        assert_eq!(parsed.title.as_deref(), Some("Feed"));
        assert_eq!(parsed.entries.len(), 1);
        assert_eq!(parsed.entries[0].title.as_deref(), Some("Item"));
        let atom = br#"<feed xmlns="http://www.w3.org/2005/Atom"><id>urn:f</id><title>Atom</title><updated>2024-01-01T00:00:00Z</updated><entry><id>urn:e</id><title>Entry</title><updated>2024-01-01T00:00:00Z</updated></entry></feed>"#;
        assert_eq!(parse_xml(atom).unwrap().entries[0].id, "urn:e");
    }

    #[test]
    fn hostile_or_malformed_xml_is_rejected() {
        for body in [
            "<!DOCTYPE rss><rss/>",
            "<!DOCTYPE rss [<!ENTITY x 'secret'>]><rss>&x;</rss>",
            "<!DOCTYPE rss SYSTEM 'https://example.test/x'><rss/>",
            "<?xml version='1.0' encoding='UTF-16'?><rss/>",
            "<rss><channel></rss>",
            "<rss>",
            "<rss a='1' a='2'/>",
            "<rss a=x/>",
            "<rss>&unknown;</rss>",
            "<rss/><rss/>",
            "<rss>&#0;</rss>",
            "<rss a='&#0;'/>",
            "<rss>]]></rss>",
            "<?xml version='1.0' version='1.0'?><rss/>",
            "<?xml version='1.0' standalone='yes' encoding='UTF-8'?><rss/>",
        ] {
            assert_eq!(
                parse_xml(body.as_bytes()),
                Err(ParseError::InvalidMarkup),
                "{body}"
            );
        }
        assert_eq!(
            parse_xml(b"<rss>\xff</rss>"),
            Err(ParseError::InvalidMarkup)
        );
    }

    #[test]
    fn html_extracts_without_script_execution() {
        let html = br#"<!DOCTYPE html><html><head><title> A  title </title><meta property="OG:DESCRIPTION" content=" A  description "><script type="application/ld+json">{"@graph":[{"datePublished":"2024-02-03"}]}</script></head><body>Hello <b>world</b><style>hidden</style><script>secret()</script><noscript>fallback</noscript></body></html>"#;
        let parsed = parse_html(html).unwrap();
        assert_eq!(parsed.text, "Hello world");
        assert_eq!(
            parsed.metadata.get("title").map(String::as_str),
            Some("A title")
        );
        assert_eq!(
            parsed.metadata.get("og:description").map(String::as_str),
            Some("A description")
        );
        assert_eq!(parsed.publication_dates, ["2024-02-03"]);
    }

    #[test]
    fn size_and_extraction_limits_are_enforced() {
        let oversized = vec![b' '; MAX_MARKUP_BYTES + 1];
        assert_eq!(parse_xml(&oversized), Err(ParseError::TooLarge));
        assert_eq!(parse_html(&oversized), Err(ParseError::TooLarge));
        let prefix = b"<rss version='2.0'><channel><title>Feed</title><description>";
        let suffix = b"</description></channel></rss>";
        let mut exact_feed = prefix.to_vec();
        exact_feed.resize(MAX_MARKUP_BYTES - suffix.len(), b'a');
        exact_feed.extend_from_slice(suffix);
        assert_eq!(exact_feed.len(), MAX_MARKUP_BYTES);
        assert_eq!(
            parse_xml(&exact_feed).unwrap().title.as_deref(),
            Some("Feed")
        );
        let almost_full = format!("<body>{} b</body>", "a".repeat(MAX_TEXT - 1));
        let parsed = parse_html(almost_full.as_bytes()).unwrap();
        assert_eq!(parsed.text.len(), MAX_TEXT);
        assert!(parsed.text.ends_with(' '));
        let mut exact = b"<html><body>".to_vec();
        exact.resize(MAX_MARKUP_BYTES - 14, b'a');
        exact.extend_from_slice(b"</body></html>");
        assert_eq!(exact.len(), MAX_MARKUP_BYTES);
        assert!(parse_html(&exact).unwrap().text.len() <= MAX_TEXT);
        let deep = format!(
            "{}{}",
            "<x>".repeat(MAX_DEPTH + 1),
            "</x>".repeat(MAX_DEPTH + 1)
        );
        assert_eq!(parse_xml(deep.as_bytes()), Err(ParseError::InvalidMarkup));
    }
}
