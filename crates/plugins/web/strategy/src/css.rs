use crate::{StrategyError, strip_html};
use std::sync::LazyLock;

static ATTR_PATTERN: LazyLock<Result<regex::Regex, regex::Error>> = LazyLock::new(|| {
    regex::Regex::new(r#"(?i)([a-z_:][a-z0-9_:.-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?"#)
});
static TAG_PATTERN: LazyLock<Result<regex::Regex, regex::Error>> =
    LazyLock::new(|| regex::Regex::new(r"(?is)<\s*(/?)\s*([a-z][a-z0-9:-]*)([^>]*)>"));

struct Element<'a> {
    tag: String,
    attrs: Vec<(String, String)>,
    parent: Option<usize>,
    content_start: usize,
    content_end: usize,
    source: &'a str,
}

struct Selector {
    tag: Option<String>,
    id: Option<String>,
    classes: Vec<String>,
    attrs: Vec<(String, Option<String>)>,
}

fn selector(input: &str) -> Result<Selector, StrategyError> {
    let mut s = Selector {
        tag: None,
        id: None,
        classes: Vec::new(),
        attrs: Vec::new(),
    };
    let mut rest = input;
    while !rest.is_empty() {
        let prefix = rest.as_bytes()[0] as char;
        if prefix == '[' {
            let end = rest.find(']').ok_or(StrategyError::InvalidSelector)?;
            let attr = rest[1..end].trim();
            let (key, value) = attr.split_once('=').map_or((attr, None), |(k, v)| {
                (
                    k.trim(),
                    Some(v.trim().trim_matches(['\'', '"']).to_owned()),
                )
            });
            if key.is_empty() {
                return Err(StrategyError::InvalidSelector);
            }
            s.attrs.push((key.to_ascii_lowercase(), value));
            rest = &rest[end + 1..];
        } else {
            let offset = usize::from(matches!(prefix, '#' | '.'));
            let body = &rest[offset..];
            let end = body.find(['#', '.', '[']).unwrap_or(body.len());
            let name = &body[..end];
            if name.is_empty()
                || !name
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '*'))
            {
                return Err(StrategyError::InvalidSelector);
            }
            match prefix {
                '#' => {
                    if s.id.replace(name.to_owned()).is_some() {
                        return Err(StrategyError::InvalidSelector);
                    }
                }
                '.' => s.classes.push(name.to_owned()),
                _ => {
                    if s.tag.replace(name.to_ascii_lowercase()).is_some() {
                        return Err(StrategyError::InvalidSelector);
                    }
                }
            }
            rest = &body[end..];
        }
    }
    Ok(s)
}

fn attr<'a>(element: &'a Element<'_>, name: &str) -> Option<&'a str> {
    element
        .attrs
        .iter()
        .find(|(k, _)| k == name)
        .map(|(_, v)| v.as_str())
}
fn matches_selector(element: &Element<'_>, s: &Selector) -> bool {
    s.tag.as_ref().is_none_or(|t| t == "*" || t == &element.tag)
        && s.id
            .as_deref()
            .is_none_or(|id| attr(element, "id") == Some(id))
        && s.classes.iter().all(|class| {
            attr(element, "class").is_some_and(|v| v.split_whitespace().any(|c| c == class))
        })
        && s.attrs.iter().all(|(k, v)| {
            attr(element, k)
                .is_some_and(|actual| v.as_ref().is_none_or(|expected| expected == actual))
        })
}

fn attributes(input: &str) -> Vec<(String, String)> {
    match &*ATTR_PATTERN {
        Ok(re) => re
            .captures_iter(input)
            .filter_map(|m| {
                Some((
                    m.get(1)?.as_str().to_ascii_lowercase(),
                    m.get(2)
                        .or_else(|| m.get(3))
                        .or_else(|| m.get(4))
                        .map_or("", |v| v.as_str())
                        .to_owned(),
                ))
            })
            .collect(),
        Err(_) => Vec::new(),
    }
}

fn parse_html(input: &str) -> Vec<Element<'_>> {
    let tags = match &*TAG_PATTERN {
        Ok(re) => re,
        Err(_) => return Vec::new(),
    };
    let mut nodes: Vec<Element<'_>> = Vec::new();
    let mut stack: Vec<usize> = Vec::new();
    for token in tags.captures_iter(input) {
        let (Some(full), Some(name), Some(close), Some(tail)) =
            (token.get(0), token.get(2), token.get(1), token.get(3))
        else {
            continue;
        };
        let tag = name.as_str().to_ascii_lowercase();
        if !close.as_str().is_empty() {
            if let Some(pos) = stack.iter().rposition(|index| nodes[*index].tag == tag) {
                for index in stack.drain(pos..) {
                    nodes[index].content_end = full.start();
                }
            }
        } else {
            let parent = stack.last().copied();
            let index = nodes.len();
            nodes.push(Element {
                tag: tag.clone(),
                attrs: attributes(tail.as_str()),
                parent,
                content_start: full.end(),
                content_end: input.len(),
                source: input,
            });
            if !tail.as_str().trim_end().ends_with('/')
                && !matches!(
                    tag.as_str(),
                    "area"
                        | "base"
                        | "br"
                        | "col"
                        | "embed"
                        | "hr"
                        | "img"
                        | "input"
                        | "link"
                        | "meta"
                        | "param"
                        | "source"
                        | "track"
                        | "wbr"
                )
            {
                stack.push(index);
            }
        }
    }
    nodes
}

/// Select matching element text from a bounded HTML fragment.
pub fn extract(input: &str, query: &str, limit: usize) -> Result<Vec<String>, StrategyError> {
    if input.len() > 8 * 1024 * 1024 {
        return Err(StrategyError::InputTooLarge);
    }
    let normalized = query.replace('>', " > ");
    let mut selectors = Vec::new();
    let mut child = false;
    for part in normalized.split_whitespace() {
        if part == ">" {
            if selectors.is_empty() || child {
                return Err(StrategyError::InvalidSelector);
            }
            child = true;
        } else {
            selectors.push((selector(part)?, child));
            child = false;
        }
    }
    if selectors.is_empty() || child {
        return Err(StrategyError::InvalidSelector);
    }
    if limit == 0 {
        return Ok(Vec::new());
    }
    let elements = parse_html(input);
    let mut result = Vec::new();
    for (index, element) in elements.iter().enumerate() {
        if !matches_selector(element, &selectors[selectors.len() - 1].0) {
            continue;
        }
        let mut current = index;
        let mut matched = true;
        for i in (1..selectors.len()).rev() {
            let mut parent = elements[current].parent;
            let direct = selectors[i].1;
            while let Some(p) = parent {
                if matches_selector(&elements[p], &selectors[i - 1].0) {
                    current = p;
                    break;
                }
                if direct {
                    parent = None;
                    break;
                }
                parent = elements[p].parent;
            }
            if parent.is_none() {
                matched = false;
                break;
            }
        }
        if matched {
            result.push(strip_html(
                &element.source[element.content_start..element.content_end],
            ));
            if result.len() == limit {
                break;
            }
        }
    }
    Ok(result)
}
