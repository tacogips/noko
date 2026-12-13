//! Authored PublicWeb projection over a single offline HTML parse.
use super::{
    Html, MAX_DEPTH, MAX_EVENTS, MAX_FIELD, MAX_TEXT, ParseError, Selector, html_publication_dates,
    input, normalized,
};
use noko_regexpx::{RegexOptions, Regexpx};
use scraper::{ElementRef, node::Element};
use std::collections::{BTreeMap, HashSet};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use url::Url;

const MAX_LINKS: usize = 50;
const MAX_LINK_CHARS: usize = 4096;
const MAX_REGION_CANDIDATES: usize = 64;
const MIN_REGION_CHARS: usize = 80;
// Regions overlap. Every traversal draws from the same document budget.
const MAX_PAGE_WORK: usize = 4 * MAX_EVENTS;

/// Authored path expression applied only to same-origin links in a page.
#[derive(Clone)]
pub struct PageLinkPattern(Regexpx);

impl PageLinkPattern {
    pub fn new(pattern: &str) -> Result<Self, ParseError> {
        if pattern.is_empty() || pattern.len() > 512 {
            return Err(ParseError::InvalidMarkup);
        }
        Regexpx::compile(pattern, RegexOptions::default())
            .map(Self)
            .map_err(|_| ParseError::InvalidMarkup)
    }

    pub fn matches(&self, base: &Url, url: &Url) -> Result<bool, ParseError> {
        if base.origin() != url.origin() {
            return Ok(false);
        }
        self.0
            .is_match(url.path())
            .map_err(|_| ParseError::InvalidMarkup)
    }
}

/// The fields acquired by the authored PublicWeb page and parse actions.
pub struct PageProjection {
    pub title: String,
    pub text: String,
    pub links: Vec<String>,
    pub published_at: Option<String>,
    pub canonical: Option<String>,
}

/// Extract only the requested projection. Head-only mode never visits article
/// text, script data, or anchor links.
pub fn parse_page(
    bytes: &[u8],
    base: &Url,
    metadata_only: bool,
    link_pattern: Option<&PageLinkPattern>,
    deadline: Instant,
    cancel: &CancellationToken,
) -> Result<PageProjection, ParseError> {
    let mut work = PageWork {
        remaining: MAX_PAGE_WORK,
        deadline,
        cancel,
    };
    work.charge(1)?;
    let html = Html::parse_document(input(bytes)?);
    work.charge(1)?;
    let metadata = page_metadata(&html, metadata_only, &mut work)?;
    let head = |keys| first_value(&metadata, keys).map(str::to_owned);
    let date = head(&["article:published_time", "datepublished", "date"]);
    if metadata_only {
        let mut canonical = None;
        for element in html.select(&selector("head link[rel][href]")?) {
            if !checked_visible(element, &mut work)? {
                continue;
            }
            let value = element.value();
            if value
                .attr("rel")
                .is_some_and(|rel| rel.eq_ignore_ascii_case("canonical"))
                && let Some(href) = value.attr("href").map(str::trim)
                && !href.is_empty()
                && href.len() <= MAX_LINK_CHARS
            {
                canonical = Some(href.to_owned());
                break;
            }
        }
        return Ok(PageProjection {
            title: head(&["og:title", "title"]).unwrap_or_default(),
            text: head(&["description", "og:description"]).unwrap_or_default(),
            links: Vec::new(),
            published_at: date,
            canonical,
        });
    }

    let text = page_text(&html, &mut work)?;
    let published_at = match date {
        Some(date) => Some(date),
        None => html_publication_dates(&html)?.into_iter().next(),
    };
    Ok(PageProjection {
        title: head(&["title"]).unwrap_or_default(),
        text,
        links: collect_links(&html, base, link_pattern, &mut work)?,
        published_at,
        canonical: None,
    })
}

struct PageWork<'a> {
    remaining: usize,
    deadline: Instant,
    cancel: &'a CancellationToken,
}

impl PageWork<'_> {
    fn charge(&mut self, count: usize) -> Result<(), ParseError> {
        if self.cancel.is_cancelled() || Instant::now() >= self.deadline {
            return Err(ParseError::TooLarge);
        }
        self.remaining = self
            .remaining
            .checked_sub(count)
            .ok_or(ParseError::TooLarge)?;
        Ok(())
    }
}

fn page_metadata(
    html: &Html,
    head_only: bool,
    work: &mut PageWork<'_>,
) -> Result<BTreeMap<String, String>, ParseError> {
    let mut metadata = BTreeMap::new();
    for element in html.select(&selector("head title")?) {
        if checked_visible(element, work)? {
            let title = element.text().collect::<String>();
            work.charge(title.len() / 64 + 1)?;
            metadata.insert("title".into(), normalized(&title, MAX_FIELD));
            break;
        }
    }
    for element in html.select(&selector(if head_only { "head meta" } else { "meta" })?) {
        work.charge(1)?;
        let value = element.value();
        let name = value.attr("property").or_else(|| value.attr("name"));
        let Some(name) = name.map(|name| name.trim().to_ascii_lowercase()) else {
            continue;
        };
        if !matches!(
            name.as_str(),
            "og:title"
                | "og:description"
                | "description"
                | "article:published_time"
                | "datepublished"
                | "date"
        ) || metadata.contains_key(&name)
            || !checked_visible(element, work)?
        {
            continue;
        }
        if let Some(content) = value.attr("content") {
            work.charge(content.len() / 64 + 1)?;
            metadata.insert(name, normalized(content, MAX_FIELD));
        }
    }
    Ok(metadata)
}

fn first_value<'a>(metadata: &'a BTreeMap<String, String>, keys: &[&str]) -> Option<&'a str> {
    keys.iter().find_map(|key| {
        metadata
            .get(*key)
            .map(String::as_str)
            .filter(|value| !value.is_empty())
    })
}

fn selector(query: &str) -> Result<Selector, ParseError> {
    Selector::parse(query).map_err(|_| ParseError::InvalidMarkup)
}

fn hidden(element: &Element) -> bool {
    if matches!(
        element.name(),
        "script" | "style" | "noscript" | "iframe" | "svg" | "template"
    ) || element.attr("hidden").is_some()
        || element
            .attr("aria-hidden")
            .is_some_and(|value| value.eq_ignore_ascii_case("true"))
    {
        return true;
    }
    element.attr("style").is_some_and(|style| {
        style.split(';').any(|rule| {
            let Some((key, value)) = rule.split_once(':') else {
                return false;
            };
            let value = value.split('!').next().unwrap_or_default().trim();
            (key.trim().eq_ignore_ascii_case("display") && value.eq_ignore_ascii_case("none"))
                || (key.trim().eq_ignore_ascii_case("visibility")
                    && value.eq_ignore_ascii_case("hidden"))
        })
    })
}

pub(super) fn visible(element: &ElementRef<'_>) -> bool {
    let mut ancestors = element.ancestors();
    !hidden(element.value())
        && !ancestors
            .by_ref()
            .take(MAX_DEPTH)
            .filter_map(|ancestor| ancestor.value().as_element())
            .any(hidden)
        && ancestors.next().is_none()
}

fn checked_ancestors<'a>(
    elements: impl Iterator<Item = Option<&'a Element>>,
    work: &mut PageWork<'_>,
) -> Result<bool, ParseError> {
    for (depth, element) in elements.enumerate() {
        work.charge(1)?;
        if depth >= MAX_DEPTH {
            return Err(ParseError::TooLarge);
        }
        if let Some(element) = element
            && checked_hidden(element, work)?
        {
            return Ok(false);
        }
    }
    Ok(true)
}

fn checked_hidden(element: &Element, work: &mut PageWork<'_>) -> Result<bool, ParseError> {
    if let Some(style) = element.attr("style") {
        work.charge(style.len() / 32 + 1)?;
    }
    Ok(hidden(element))
}

fn checked_visible(element: ElementRef<'_>, work: &mut PageWork<'_>) -> Result<bool, ParseError> {
    work.charge(1)?;
    Ok(!checked_hidden(element.value(), work)?
        && checked_ancestors(
            element
                .ancestors()
                .map(|ancestor| ancestor.value().as_element()),
            work,
        )?)
}

fn visible_text(element: ElementRef<'_>, work: &mut PageWork<'_>) -> Result<String, ParseError> {
    let mut text = String::new();
    for node in element.descendants() {
        work.charge(1)?;
        let Some(part) = node.value().as_text() else {
            continue;
        };
        if !checked_ancestors(
            node.ancestors()
                .map(|ancestor| ancestor.value().as_element()),
            work,
        )? {
            continue;
        }
        work.charge(part.len() / 64 + 1)?;
        for word in part.split_whitespace() {
            if !text.is_empty() && text.len() < MAX_TEXT {
                text.push(' ');
            }
            let mut end = word.len().min(MAX_TEXT - text.len());
            while !word.is_char_boundary(end) {
                end -= 1;
            }
            text.push_str(&word[..end]);
            if end < word.len() || text.len() == MAX_TEXT {
                return Ok(text);
            }
        }
    }
    Ok(text)
}

fn page_text(html: &Html, work: &mut PageWork<'_>) -> Result<String, ParseError> {
    let regions = selector("article, main, [role='main' i]")?;
    let mut best: Option<(bool, usize, String)> = None;
    let mut candidates = 0;
    for element in html.select(&regions) {
        if !checked_visible(element, work)? {
            continue;
        }
        candidates += 1;
        if candidates > MAX_REGION_CANDIDATES {
            return Err(ParseError::TooLarge);
        }
        let text = visible_text(element, work)?;
        let score = text.chars().filter(|char| !char.is_whitespace()).count();
        if score >= MIN_REGION_CHARS {
            let rank = (element.value().name() == "article", score);
            if best
                .as_ref()
                .is_none_or(|(article, score, _)| rank > (*article, *score))
            {
                best = Some((rank.0, rank.1, text));
            }
        }
    }
    if let Some((_, _, text)) = best {
        return Ok(text);
    }
    html.select(&selector("body")?)
        .next()
        .map_or_else(|| Ok(String::new()), |element| visible_text(element, work))
}

fn collect_links(
    html: &Html,
    base: &Url,
    pattern: Option<&PageLinkPattern>,
    work: &mut PageWork<'_>,
) -> Result<Vec<String>, ParseError> {
    let mut links = Vec::new();
    let mut seen = HashSet::new();
    for element in html.select(&selector("a[href]")?) {
        if !checked_visible(element, work)? {
            continue;
        }
        let Some(href) = element.value().attr("href") else {
            continue;
        };
        if href.len() > MAX_LINK_CHARS {
            continue;
        }
        work.charge(href.len() / 64 + 1)?;
        let Ok(url) = base.join(href) else { continue };
        if url.scheme() != "https"
            || !url.username().is_empty()
            || url.password().is_some()
            || url.port_or_known_default() != Some(443)
            || url.as_str().len() > MAX_LINK_CHARS
        {
            continue;
        }
        if let Some(pattern) = pattern
            && !pattern.matches(base, &url)?
        {
            continue;
        }
        if seen.insert(url.clone()) {
            links.push(url.into());
            if links.len() == MAX_LINKS {
                break;
            }
        }
    }
    Ok(links)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn nested_regions(regions: usize, runs: usize) -> String {
        format!(
            "<body>{}{}{}</body>",
            "<main>".repeat(regions),
            "<p>visible paragraph content</p>".repeat(runs),
            "</main>".repeat(regions),
        )
    }

    #[test]
    fn overlapping_regions_charge_one_shared_work_budget() {
        let base = Url::parse("https://example.test/").unwrap();
        let cancel = CancellationToken::new();
        let deadline = Instant::now() + Duration::from_secs(15);
        let accepted = nested_regions(62, 120);
        assert!(parse_page(accepted.as_bytes(), &base, false, None, deadline, &cancel).is_ok());
        let adversarial = nested_regions(62, 520);
        assert!(matches!(
            parse_page(
                adversarial.as_bytes(),
                &base,
                false,
                None,
                deadline,
                &cancel
            ),
            Err(ParseError::TooLarge)
        ));
        assert!(
            Instant::now() < deadline,
            "must hit work budget before the deadline"
        );
    }

    #[test]
    fn deadline_and_cancellation_bound_work_before_document_parsing() {
        let base = Url::parse("https://example.test/").unwrap();
        let cancel = CancellationToken::new();
        for deadline in [Instant::now(), Instant::now() + Duration::from_secs(5)] {
            assert!(matches!(
                parse_page(
                    b"<head><title>Title</title></head>",
                    &base,
                    true,
                    None,
                    deadline,
                    &cancel
                ),
                Err(ParseError::TooLarge)
            ));
            cancel.cancel();
        }
    }
}
