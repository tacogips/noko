//! Bounded extraction from persisted strategy rules.
use serde_json::{Value, json};

pub(crate) fn extract(
    rules: &Value,
    body: &str,
    base: &str,
    limit: usize,
) -> Result<Vec<Value>, String> {
    match rules.get("kind").and_then(Value::as_str) {
        Some("feed") => noko_plugin_web_strategy::extract_feed(body, base, limit)
            .map(|items| items.into_iter().map(|item| json!({"url":item.url,"title":item.title,"published":item.published.map(|t| t.to_rfc3339())})).collect())
            .map_err(|_| "invalid feed".to_owned()),
        Some("json") => {
            let document: Value = serde_json::from_str(body).map_err(|_| "invalid JSON")?;
            let path = rules.get("path").and_then(Value::as_str).ok_or("missing JSON path")?;
            let selected = noko_plugin_web_strategy::json_path(&document, path)
                .map_err(|_| "invalid JSON path")?.ok_or("JSON path not found")?;
            Ok(match selected {
                Value::Array(items) => items.iter().take(limit).cloned().collect(),
                value => vec![value.clone()],
            })
        }
        Some("css") => {
            let selector = rules.get("selector").and_then(Value::as_str).ok_or("missing CSS selector")?;
            noko_plugin_web_strategy::extract_css(body, selector, limit)
                .map(|items| items.into_iter().map(|s| json!({"text":s})).collect())
                .map_err(|_| "invalid CSS selector".to_owned())
        }
        _ => Err("unsupported strategy kind".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn extracts_json_without_narrowing_and_limits_results() {
        let rules = json!({"kind":"json","path":"$.items"});
        let output = extract(
            &rules,
            r#"{"items":[{"id":9007199254740993},2]}"#,
            "https://example.com/",
            1,
        )
        .unwrap();
        assert_eq!(output.len(), 1);
        assert_eq!(output[0]["id"].as_u64(), Some(9007199254740993));
    }
    #[test]
    fn extracts_css_and_rejects_unknown_rules() {
        let rules = json!({"kind":"css","selector":"main > p.notice"});
        assert_eq!(
            extract(
                &rules,
                "<main><p class='notice'>Hello</p></main>",
                "https://example.com/",
                2
            )
            .unwrap(),
            vec![json!({"text":"Hello"})]
        );
        assert!(extract(&json!({"kind":"unknown"}), "", "https://example.com/", 1).is_err());
    }
}
