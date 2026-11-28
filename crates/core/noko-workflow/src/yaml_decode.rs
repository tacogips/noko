//! Fail-closed YAML workflow profile.

use serde_json::{Map, Number, Value};
use thiserror::Error;

/// YAML input does not conform to the supported profile.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
#[error("YAML line {line}, {path}: {message}")]
pub struct YamlError {
    pub line: usize,
    pub path: String,
    pub message: String,
}

struct Line {
    number: usize,
    indent: usize,
    text: String,
}
fn error(line: usize, path: &str, message: &str) -> YamlError {
    YamlError {
        line,
        path: path.into(),
        message: message.into(),
    }
}
fn uncomment(text: &str) -> &str {
    let mut quote = None;
    let mut escaped = false;
    let mut previous = ' ';
    for (index, c) in text.char_indices() {
        if quote == Some('"') && c == '\\' && !escaped {
            escaped = true;
            continue;
        }
        if !escaped {
            if quote == Some(c) {
                quote = None;
            } else if quote.is_none() && matches!(c, '\'' | '"') {
                quote = Some(c);
            } else if quote.is_none() && c == '#' && previous.is_whitespace() {
                return &text[..index];
            }
        }
        escaped = false;
        previous = c;
    }
    text
}
fn colon(text: &str) -> Option<usize> {
    let mut quote = None;
    let mut escaped = false;
    let mut depth = 0usize;
    for (index, c) in text.char_indices() {
        if quote == Some('"') && c == '\\' && !escaped {
            escaped = true;
            continue;
        }
        if !escaped {
            if quote == Some(c) {
                quote = None;
            } else if quote.is_none() {
                match c {
                    '\'' | '"' => quote = Some(c),
                    '[' | '{' => depth += 1,
                    ']' | '}' => depth = depth.saturating_sub(1),
                    ':' if depth == 0
                        && text[index + 1..]
                            .chars()
                            .next()
                            .is_none_or(char::is_whitespace) =>
                    {
                        return Some(index);
                    }
                    _ => {}
                }
            }
        }
        escaped = false;
    }
    None
}
fn yaml_quoted(input: &str, line: usize, path: &str) -> Result<Value, YamlError> {
    if let Ok(value) = crate::json_decode::decode_authored_json(input.as_bytes())
        && value.is_string()
    {
        return Ok(value);
    }
    if input.len() < 2 || !input.ends_with('"') {
        return Err(error(line, path, "unclosed quoted scalar"));
    }
    let mut chars = input[1..input.len() - 1].chars();
    let mut result = String::new();
    while let Some(c) = chars.next() {
        if c == '"' {
            return Err(error(line, path, "unexpected quote"));
        }
        if c != '\\' {
            result.push(c);
            continue;
        }
        let escape = chars
            .next()
            .ok_or_else(|| error(line, path, "unclosed escape"))?;
        let decoded = match escape {
            '0' => '\0',
            'a' => '\u{7}',
            'b' => '\u{8}',
            't' | '\t' => '\t',
            'n' => '\n',
            'v' => '\u{b}',
            'f' => '\u{c}',
            'r' => '\r',
            'e' => '\u{1b}',
            ' ' => ' ',
            '"' => '"',
            '/' => '/',
            '\\' => '\\',
            'N' => '\u{85}',
            '_' => '\u{a0}',
            'L' => '\u{2028}',
            'P' => '\u{2029}',
            'x' | 'u' | 'U' => {
                let count = match escape {
                    'x' => 2,
                    'u' => 4,
                    _ => 8,
                };
                let mut code = 0_u32;
                for _ in 0..count {
                    let digit = chars
                        .next()
                        .and_then(|c| c.to_digit(16))
                        .ok_or_else(|| error(line, path, "invalid Unicode escape"))?;
                    code = code
                        .checked_mul(16)
                        .and_then(|n| n.checked_add(digit))
                        .ok_or_else(|| error(line, path, "invalid Unicode escape"))?;
                }
                char::from_u32(code).ok_or_else(|| error(line, path, "invalid Unicode scalar"))?
            }
            _ => return Err(error(line, path, "invalid quoted scalar escape")),
        };
        result.push(decoded);
    }
    Ok(Value::String(result))
}
fn scalar(raw: &str, line: usize, path: &str) -> Result<Value, YamlError> {
    let s = raw.trim();
    if s.is_empty() || matches!(s, "null" | "~") {
        return Ok(Value::Null);
    }
    if s.starts_with('"') {
        return yaml_quoted(s, line, path);
    }
    if s.starts_with('{') || s.starts_with('[') {
        return crate::json_decode::decode_authored_json(s.as_bytes())
            .map_err(|e| error(line, path, &e.to_string()));
    }
    if s.starts_with('\'') {
        if s.len() < 2 || !s.ends_with('\'') {
            return Err(error(line, path, "unclosed quoted scalar"));
        }
        let interior = &s[1..s.len() - 1];
        let mut output = String::new();
        let mut chars = interior.chars();
        while let Some(c) = chars.next() {
            if c == '\'' && chars.next() != Some('\'') {
                return Err(error(line, path, "invalid single quote escape"));
            }
            output.push(c);
        }
        return Ok(Value::String(output));
    }
    if s.starts_with(['&', '*', '!', '>', '?', '|'])
        || s == "<<"
        || s == "---"
        || s == "..."
        || s.starts_with(']')
        || s.starts_with('}')
    {
        return Err(error(line, path, "unsupported YAML syntax"));
    }
    if s.chars().any(|c| matches!(c, '[' | ']' | '{' | '}'))
        || s.split_whitespace()
            .any(|token| token.starts_with(['&', '*', '!', '\'', '"']))
    {
        return Err(error(line, path, "unsupported YAML syntax in plain scalar"));
    }
    if matches!(
        s.to_ascii_lowercase().as_str(),
        ".inf" | "+.inf" | "-.inf" | ".nan" | "+.nan" | "-.nan"
    ) {
        return Err(error(line, path, "non-finite number"));
    }
    match s {
        "true" => return Ok(Value::Bool(true)),
        "false" => return Ok(Value::Bool(false)),
        _ => {}
    }
    let unsigned = s.strip_prefix(['+', '-']).unwrap_or(s);
    if !unsigned.is_empty() && unsigned.bytes().all(|b| b.is_ascii_digit()) {
        if s.starts_with('-') {
            return s
                .parse::<i64>()
                .map(|v| Value::Number(v.into()))
                .map_err(|_| error(line, path, "integer out of range"));
        }
        return unsigned
            .parse::<u64>()
            .map(|v| Value::Number(v.into()))
            .map_err(|_| error(line, path, "integer out of range"));
    }
    if (s.contains('.') || s.contains('e') || s.contains('E'))
        && let Ok(value) = s.parse::<f64>()
    {
        return Number::from_f64(value)
            .map(Value::Number)
            .ok_or_else(|| error(line, path, "non-finite number"));
    }
    Ok(Value::String(s.into()))
}
fn key(raw: &str, line: usize, path: &str) -> Result<String, YamlError> {
    let v = scalar(raw, line, path)?;
    match v {
        Value::String(s) if s != "<<" && !s.is_empty() => Ok(s),
        _ => Err(error(line, path, "mapping key must be a string")),
    }
}
fn insert(
    map: &mut Map<String, Value>,
    key: String,
    value: Value,
    line: usize,
    path: &str,
) -> Result<(), YamlError> {
    if map.contains_key(&key) {
        return Err(error(
            line,
            &format!("{path}/{key}"),
            "duplicate mapping key",
        ));
    }
    map.insert(key, value);
    Ok(())
}
fn entry(
    lines: &[Line],
    index: &mut usize,
    indent: usize,
    text: &str,
    line: usize,
    path: &str,
    map: &mut Map<String, Value>,
) -> Result<(), YamlError> {
    let split = colon(text).ok_or_else(|| error(line, path, "expected mapping entry"))?;
    let k = key(text[..split].trim(), line, path)?;
    let child_path = format!("{path}/{}", k.replace('~', "~0").replace('/', "~1"));
    let rest = text[split + 1..].trim();
    let value = if rest.is_empty() {
        if *index < lines.len() && lines[*index].indent > indent {
            parse(lines, index, lines[*index].indent, &child_path)?
        } else {
            Value::Null
        }
    } else {
        scalar(rest, line, &child_path)?
    };
    insert(map, k, value, line, path)
}
fn parse(lines: &[Line], index: &mut usize, indent: usize, path: &str) -> Result<Value, YamlError> {
    let sequence = lines[*index].text == "-" || lines[*index].text.starts_with("- ");
    let mut list = Vec::new();
    let mut map = Map::new();
    while *index < lines.len() && lines[*index].indent == indent {
        let current = &lines[*index];
        let is_item = current.text == "-" || current.text.starts_with("- ");
        if sequence != is_item {
            return Err(error(current.number, path, "mixed sequence and mapping"));
        }
        *index += 1;
        if sequence {
            let rest = current.text[1..].trim();
            let child_path = format!("{path}/{}", list.len());
            let value = if rest.is_empty() {
                if *index < lines.len() && lines[*index].indent > indent {
                    parse(lines, index, lines[*index].indent, &child_path)?
                } else {
                    Value::Null
                }
            } else if colon(rest).is_some() {
                let mut item = Map::new();
                entry(
                    lines,
                    index,
                    indent + 2,
                    rest,
                    current.number,
                    &child_path,
                    &mut item,
                )?;
                if *index < lines.len() && lines[*index].indent > indent {
                    let child_indent = lines[*index].indent;
                    while *index < lines.len() && lines[*index].indent == child_indent {
                        let next = &lines[*index];
                        *index += 1;
                        entry(
                            lines,
                            index,
                            child_indent,
                            &next.text,
                            next.number,
                            &child_path,
                            &mut item,
                        )?;
                    }
                }
                Value::Object(item)
            } else {
                scalar(rest, current.number, &child_path)?
            };
            list.push(value);
        } else {
            entry(
                lines,
                index,
                indent,
                &current.text,
                current.number,
                path,
                &mut map,
            )?;
        }
    }
    Ok(if sequence {
        Value::Array(list)
    } else {
        Value::Object(map)
    })
}

/// Decode the supported single-document YAML workflow profile.
pub fn decode_authored_yaml(input: &str) -> Result<Value, YamlError> {
    let mut lines = Vec::new();
    let mut started = false;
    let mut ended = false;
    let raw_lines: Vec<_> = input.lines().collect();
    let mut index = 0;
    while index < raw_lines.len() {
        let line = raw_lines[index];
        let line_number = index + 1;
        index += 1;
        let indent = line.bytes().take_while(|b| *b == b' ').count();
        if line[indent..].starts_with('\t') {
            return Err(error(line_number, "", "tabs in indentation"));
        }
        let text = uncomment(&line[indent..]).trim_end();
        if text.is_empty() {
            continue;
        }
        if text == "---" && !started && !ended {
            started = true;
            continue;
        }
        if text == "..." && started && !ended {
            ended = true;
            continue;
        }
        if ended || text == "---" {
            return Err(error(line_number, "", "multiple YAML documents"));
        }
        started = true;
        let mut stored = text.to_owned();
        if let Some(split) = colon(text) {
            let indicator = text[split + 1..].trim();
            if matches!(indicator, "|" | "|-") {
                let parent_indent = indent + usize::from(text.starts_with("- ")) * 2;
                let start = index;
                let mut content_indent = None;
                while index < raw_lines.len() {
                    let raw = raw_lines[index];
                    let spaces = raw.bytes().take_while(|b| *b == b' ').count();
                    if !raw.trim().is_empty() {
                        if spaces <= parent_indent {
                            break;
                        }
                        content_indent =
                            Some(content_indent.map_or(spaces, |old: usize| old.min(spaces)));
                    }
                    index += 1;
                }
                let content_indent = content_indent.unwrap_or(parent_indent + 1);
                let mut parts = Vec::new();
                for raw in &raw_lines[start..index] {
                    if raw.trim().is_empty() {
                        parts.push("");
                    } else {
                        parts.push(&raw[content_indent..]);
                    }
                }
                let mut literal = parts.join("\n");
                while literal.ends_with('\n') {
                    literal.pop();
                }
                if indicator == "|" && !parts.is_empty() {
                    literal.push('\n');
                }
                let encoded = serde_json::to_string(&literal)
                    .map_err(|e| error(line_number, "", &e.to_string()))?;
                stored = format!("{} {encoded}", &text[..=split]);
            }
        }
        lines.push(Line {
            number: line_number,
            indent,
            text: stored,
        });
    }
    if lines.is_empty() {
        return Err(error(1, "", "empty document"));
    }
    if lines[0].indent != 0 {
        return Err(error(lines[0].number, "", "unexpected indentation"));
    }
    let mut index = 0;
    let value = parse(&lines, &mut index, 0, "")?;
    if index != lines.len() {
        return Err(error(lines[index].number, "", "unexpected indentation"));
    }
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn design_example_matches_json_and_materialization() {
        let yaml = "id: demo\ndefaults:\n  stallRecovery:\n    enabled: true\n    checkIntervalSeconds: 30\n    stallThresholdSeconds: 180\nnodes:\n  - id: n1\n    kind: agent\n    stallRecovery:\n      stallThresholdSeconds: 120\n";
        let json = br#"{"id":"demo","defaults":{"stallRecovery":{"enabled":true,"checkIntervalSeconds":30,"stallThresholdSeconds":180}},"nodes":[{"id":"n1","kind":"agent","stallRecovery":{"stallThresholdSeconds":120}}]}"#;
        let a = decode_authored_yaml(yaml).unwrap();
        let b = crate::decode::decode_authored_json(json).unwrap();
        assert_eq!(a, b);
        let materialize = |value| {
            crate::model::WorkflowDefinition::materialize(serde_json::from_value(value).unwrap())
                .unwrap()
        };
        assert_eq!(materialize(a), materialize(b));
        let wrong_bool =
            decode_authored_yaml("defaults:\n  stallRecovery:\n    enabled: yes\n").unwrap();
        assert!(crate::validate::validate_raw_stall_policies(&wrong_bool).is_err());
        let float =
            decode_authored_yaml("defaults:\n  stallRecovery:\n    checkIntervalSeconds: 30.0\n")
                .unwrap();
        assert!(crate::validate::validate_raw_stall_policies(&float).is_err());
    }
    #[test]
    fn literal_scalars_preserve_content_and_chomping() {
        let source = "prompt: |\n  first\n\n  # literal\n    indented\n\nnext: |-\n  end\n\nitems:\n  - prompt: |\n      first\n      second\n    name: node\n";
        assert_eq!(
            decode_authored_yaml(source).unwrap(),
            json!({
                "prompt": "first\n\n# literal\n  indented\n",
                "next": "end",
                "items": [{"prompt": "first\nsecond\n", "name": "node"}]
            })
        );
    }
    #[test]
    fn mappings_sequences_and_typing() {
        let input = "---\nid: demo\ndefaults:\n  stallRecovery:\n    enabled: true\n    checkIntervalSeconds: 30\nnodes:\n  - id: n1\n    kind: agent\n...\n";
        assert_eq!(
            decode_authored_yaml(input).unwrap(),
            json!({"id":"demo", "defaults":{"stallRecovery":{"enabled":true,"checkIntervalSeconds":30}},"nodes":[{"id":"n1","kind":"agent"}]})
        );
        assert_eq!(
            decode_authored_yaml("x: yes\ny: True\n").unwrap(),
            json!({"x":"yes","y":"True"})
        );
        assert_eq!(
            decode_authored_yaml("x: \"a\\x41\\N\"\n").unwrap(),
            json!({"x":"aA\u{85}"})
        );
        assert!(decode_authored_yaml("x: \"\\xZZ\"\n").is_err());
        assert!(decode_authored_yaml("x: 1\n\"x\": 2\n").is_err());
        assert!(decode_authored_yaml("x: &a value\n").is_err());
        assert!(decode_authored_yaml("x: text &a\n").is_err());
        assert!(decode_authored_yaml("x: text [\n").is_err());
        assert!(decode_authored_yaml("x: 1\n---\ny: 2\n").is_err());
    }
}
