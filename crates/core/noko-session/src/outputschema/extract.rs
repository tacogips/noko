//! Extract candidate JSON from model output.
use serde_json::Value;

/// Extract JSON, preferring complete input, then tagged and generic fences, then a balanced object.
#[must_use]
pub fn extract_candidate(input: &str) -> Option<Value> {
    if let Ok(value) = serde_json::from_str(input.trim()) {
        return Some(value);
    }
    let mut remaining = input;
    let mut tagged = Vec::new();
    let mut generic = Vec::new();
    while let Some(open) = remaining.find("```") {
        remaining = &remaining[open + 3..];
        let Some(line_end) = remaining.find('\n') else {
            break;
        };
        let language = remaining[..line_end].trim();
        remaining = &remaining[line_end + 1..];
        let Some(close) = remaining.find("```") else {
            break;
        };
        let content = remaining[..close].trim();
        if language.eq_ignore_ascii_case("json") {
            tagged.push(content);
        } else if language.is_empty() {
            generic.push(content);
        }
        remaining = &remaining[close + 3..];
    }
    for candidate in tagged.into_iter().chain(generic) {
        if let Ok(value) = serde_json::from_str(candidate) {
            return Some(value);
        }
    }
    let mut depth = 0usize;
    let mut start = 0usize;
    let mut in_string = false;
    let mut escaped = false;
    for (index, ch) in input.char_indices() {
        if depth == 0 {
            if ch == '{' {
                depth = 1;
                start = index;
                in_string = false;
                escaped = false;
            }
            continue;
        }
        if in_string {
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_string = false;
            }
        } else {
            match ch {
                '"' => in_string = true,
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if depth == 0
                        && let Ok(value) = serde_json::from_str(&input[start..=index])
                    {
                        return Some(value);
                    }
                }
                _ => {}
            }
        }
    }
    None
}
