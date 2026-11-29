use crate::{Item, StrategyError, normalize_items, resolve_url, validate_feed_xml};
use chrono::{DateTime, Utc};

#[derive(Default)]
struct Node {
    name: String,
    text: String,
    attrs: Vec<(String, String)>,
    children: Vec<Node>,
}

fn decoded(input: &str) -> Result<String, StrategyError> {
    let mut result = String::new();
    let mut rest = input;
    while let Some(pos) = rest.find('&') {
        result.push_str(&rest[..pos]);
        let after = &rest[pos + 1..];
        let end = after.find(';').ok_or(StrategyError::InvalidFeed)?;
        let entity = &after[..end];
        let value = match entity {
            "amp" => '&',
            "lt" => '<',
            "gt" => '>',
            "quot" => '"',
            "apos" => '\'',
            _ => {
                let number = if let Some(hex) = entity.strip_prefix("#x") {
                    u32::from_str_radix(hex, 16).ok()
                } else {
                    entity.strip_prefix('#').and_then(|n| n.parse::<u32>().ok())
                };
                number
                    .and_then(char::from_u32)
                    .filter(|c| !c.is_control() || matches!(c, '\n' | '\r' | '\t'))
                    .ok_or(StrategyError::InvalidFeed)?
            }
        };
        result.push(value);
        rest = &after[end + 1..];
    }
    result.push_str(rest);
    Ok(result)
}

fn valid_name(name: &str) -> bool {
    let mut chars = name.chars();
    chars
        .next()
        .is_some_and(|c| c.is_ascii_alphabetic() || c == '_' || c == ':')
        && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | ':' | '-' | '.'))
}

fn tag_end(s: &str) -> Option<usize> {
    let mut quote = None;
    for (i, c) in s.char_indices() {
        match (quote, c) {
            (None, '\'' | '"') => quote = Some(c),
            (Some(q), c) if q == c => quote = None,
            (None, '>') => return Some(i),
            (None, '<') => return None,
            _ => {}
        }
    }
    None
}

fn open_tag(input: &str) -> Result<Node, StrategyError> {
    let name_end = input.find(char::is_whitespace).unwrap_or(input.len());
    let name = &input[..name_end];
    if !valid_name(name) {
        return Err(StrategyError::InvalidFeed);
    }
    let mut node = Node {
        name: name.to_owned(),
        ..Node::default()
    };
    let mut rest = &input[name_end..];
    while !rest.trim_start().is_empty() {
        if rest.len() == rest.trim_start().len() {
            return Err(StrategyError::InvalidFeed);
        }
        rest = rest.trim_start();
        let eq = rest.find('=').ok_or(StrategyError::InvalidFeed)?;
        let key = rest[..eq].trim();
        if !valid_name(key) || node.attrs.iter().any(|(k, _)| k == key) {
            return Err(StrategyError::InvalidFeed);
        }
        rest = rest[eq + 1..].trim_start();
        let quote = rest
            .chars()
            .next()
            .filter(|c| *c == '\'' || *c == '"')
            .ok_or(StrategyError::InvalidFeed)?;
        rest = &rest[1..];
        let end = rest.find(quote).ok_or(StrategyError::InvalidFeed)?;
        if rest[..end].contains('<') {
            return Err(StrategyError::InvalidFeed);
        }
        node.attrs.push((key.to_owned(), decoded(&rest[..end])?));
        rest = &rest[end + 1..];
    }
    Ok(node)
}

fn parse(xml: &str) -> Result<Node, StrategyError> {
    validate_feed_xml(xml)?;
    if xml.len() > 8 * 1024 * 1024 {
        return Err(StrategyError::InputTooLarge);
    }
    let mut rest = xml.trim_start_matches('\u{feff}');
    let mut stack: Vec<Node> = Vec::new();
    let mut root: Option<Node> = None;
    while !rest.is_empty() {
        if !rest.starts_with('<') {
            let end = rest.find('<').unwrap_or(rest.len());
            let text = decoded(&rest[..end])?;
            if let Some(node) = stack.last_mut() {
                node.text.push_str(&text);
            } else if !text.trim().is_empty() {
                return Err(StrategyError::InvalidFeed);
            }
            rest = &rest[end..];
        } else if let Some(comment) = rest.strip_prefix("<!--") {
            let end = comment.find("-->").ok_or(StrategyError::InvalidFeed)?;
            if comment[..end].contains("--") {
                return Err(StrategyError::InvalidFeed);
            }
            rest = &comment[end + 3..];
        } else if let Some(cdata) = rest.strip_prefix("<![CDATA[") {
            let end = cdata.find("]]>").ok_or(StrategyError::InvalidFeed)?;
            stack
                .last_mut()
                .ok_or(StrategyError::InvalidFeed)?
                .text
                .push_str(&cdata[..end]);
            rest = &cdata[end + 3..];
        } else if let Some(pi) = rest.strip_prefix("<?") {
            let end = pi.find("?>").ok_or(StrategyError::InvalidFeed)?;
            rest = &pi[end + 2..];
        } else {
            let end = tag_end(&rest[1..]).ok_or(StrategyError::InvalidFeed)? + 1;
            let tag = &rest[1..end];
            rest = &rest[end + 1..];
            if let Some(name) = tag.strip_prefix('/') {
                if !valid_name(name) {
                    return Err(StrategyError::InvalidFeed);
                }
                let node = stack.pop().ok_or(StrategyError::InvalidFeed)?;
                if node.name != name {
                    return Err(StrategyError::InvalidFeed);
                }
                attach(node, &mut stack, &mut root)?;
            } else {
                let empty = tag.ends_with('/');
                let node = open_tag(if empty { &tag[..tag.len() - 1] } else { tag })?;
                if empty {
                    attach(node, &mut stack, &mut root)?;
                } else {
                    if stack.len() >= 128 {
                        return Err(StrategyError::InvalidFeed);
                    }
                    stack.push(node);
                }
            }
        }
    }
    if !stack.is_empty() {
        return Err(StrategyError::InvalidFeed);
    }
    root.ok_or(StrategyError::InvalidFeed)
}

fn attach(node: Node, stack: &mut [Node], root: &mut Option<Node>) -> Result<(), StrategyError> {
    if let Some(parent) = stack.last_mut() {
        parent.children.push(node);
    } else if root.replace(node).is_some() {
        return Err(StrategyError::InvalidFeed);
    }
    Ok(())
}

fn local(name: &str) -> &str {
    name.rsplit(':').next().unwrap_or(name)
}
fn field<'a>(node: &'a Node, name: &str) -> Option<&'a Node> {
    node.children
        .iter()
        .find(|n| local(&n.name).eq_ignore_ascii_case(name))
}

pub fn extract(xml: &str, base: &str, limit: usize) -> Result<Vec<Item>, StrategyError> {
    let root = parse(xml)?;
    let entries = if local(&root.name).eq_ignore_ascii_case("rss") {
        &field(&root, "channel")
            .ok_or(StrategyError::InvalidFeed)?
            .children
    } else if local(&root.name).eq_ignore_ascii_case("feed") {
        &root.children
    } else {
        return Err(StrategyError::InvalidFeed);
    };
    let mut result = Vec::new();
    for node in entries
        .iter()
        .filter(|n| matches!(local(&n.name), "item" | "entry"))
        .take(limit)
    {
        let Some(link) = field(node, "link") else {
            continue;
        };
        let link = link
            .attrs
            .iter()
            .find(|(k, _)| k == "href")
            .map_or(link.text.as_str(), |(_, v)| v.as_str());
        let title = field(node, "title")
            .map_or("", |n| n.text.trim())
            .to_owned();
        let date = field(node, "pubDate")
            .or_else(|| field(node, "published"))
            .or_else(|| field(node, "updated"));
        let published = date
            .and_then(|n| {
                DateTime::parse_from_rfc3339(n.text.trim())
                    .or_else(|_| DateTime::parse_from_rfc2822(n.text.trim()))
                    .ok()
            })
            .map(|d| d.with_timezone(&Utc));
        result.push(Item {
            url: resolve_url(base, link.trim())?,
            title,
            published,
        });
    }
    Ok(normalize_items(result, limit))
}
