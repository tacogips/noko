//! Bounded extraction from persisted strategy rules.
use serde_json::{Value, json};

struct ExtractionPrompt<'a> {
    extractor: &'a dyn noko_plugin_web_strategy::LlmExtractor,
    rules: &'a Value,
    base: &'a str,
    limit: usize,
}

impl noko_plugin_web_strategy::LlmExtractor for ExtractionPrompt<'_> {
    fn extract(
        &self,
        body: &str,
    ) -> Result<Vec<noko_plugin_web_strategy::Item>, noko_plugin_web_strategy::StrategyError> {
        let instructions = self
            .rules
            .get("instructions")
            .and_then(Value::as_str)
            .or_else(|| self.rules.get("hints").and_then(Value::as_str))
            .unwrap_or("");
        let schema = self
            .rules
            .get("schema")
            .map_or_else(|| "null".to_owned(), Value::to_string);
        let content: String = body.chars().take(60_000).collect();
        let prompt = format!(
            "You extract structured news items from web content. Output strict JSON only.\n\nExtract the latest {} items from the following page content.\n\nPage URL: {}\nInstructions: {}\n\nEach item must be a JSON object conforming to this JSON Schema:\n{}\n\nRespond with ONLY a JSON array of item objects, newest first. No prose.\n\nPAGE CONTENT:\n{}",
            self.limit, self.base, instructions, schema, content
        );
        self.extractor.extract(&prompt)
    }
}

pub(crate) fn extract(
    rules: &Value,
    body: &str,
    base: &str,
    limit: usize,
    llm: Option<&dyn noko_plugin_web_strategy::LlmExtractor>,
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
        Some("llm") => {
            let extractor = llm.ok_or("LLM is not configured")?;
            let executor = noko_plugin_web_strategy::Executor { max_input_bytes: 8 * 1024 * 1024, max_items: limit };
            let prompt = ExtractionPrompt { extractor, rules, base, limit };
            executor.run_llm(body, &prompt)
                .map(|items| items.into_iter().map(|item| json!({"url":item.url,"title":item.title,"published":item.published.map(|t| t.to_rfc3339())})).collect())
                .map_err(|e| e.to_string())
        }
        _ => Err("unsupported strategy kind".into()),
    }
}

pub(crate) async fn extract_async(
    rules: Value,
    body: String,
    base: String,
    limit: usize,
    llm: Option<crate::llm::LlmAdapter>,
) -> Result<Vec<Value>, String> {
    tokio::task::spawn_blocking(move || {
        extract(
            &rules,
            &body,
            &base,
            limit,
            llm.as_ref()
                .map(|v| v as &dyn noko_plugin_web_strategy::LlmExtractor),
        )
    })
    .await
    .map_err(|_| "strategy extraction failed".to_owned())?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn asynchronous_extraction_preserves_json_results() {
        let rules = json!({"kind":"json", "path":"$.items"});
        let result = super::extract_async(
            rules,
            r#"{"items":[{"title":"one"}]}"#.into(),
            "https://example.test/".into(),
            5,
            None,
        )
        .await
        .unwrap();
        assert_eq!(result, vec![json!({"title":"one"})]);
    }

    #[test]
    fn llm_prompt_truncates_unicode_content_after_body_limit_check() {
        struct Capture;
        impl noko_plugin_web_strategy::LlmExtractor for Capture {
            fn extract(
                &self,
                prompt: &str,
            ) -> Result<Vec<noko_plugin_web_strategy::Item>, noko_plugin_web_strategy::StrategyError>
            {
                let content = prompt.split("PAGE CONTENT:\n").nth(1).unwrap();
                assert_eq!(content.chars().count(), 60_000);
                assert!(content.chars().all(|c| c == 'é'));
                Ok(Vec::new())
            }
        }
        let rules = json!({"kind":"llm", "hints":"Extract articles"});
        assert!(
            extract(
                &rules,
                &"é".repeat(60_001),
                "https://example.com/",
                2,
                Some(&Capture)
            )
            .is_ok()
        );
        assert!(
            extract(
                &rules,
                &"x".repeat(8 * 1024 * 1024 + 1),
                "https://example.com/",
                2,
                Some(&Capture)
            )
            .is_err()
        );
    }
    #[test]
    fn extracts_json_without_narrowing_and_limits_results() {
        let rules = json!({"kind":"json","path":"$.items"});
        let output = extract(
            &rules,
            r#"{"items":[{"id":9007199254740993},2]}"#,
            "https://example.com/",
            1,
            None,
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
                2,
                None
            )
            .unwrap(),
            vec![json!({"text":"Hello"})]
        );
        assert!(
            extract(
                &json!({"kind":"unknown"}),
                "",
                "https://example.com/",
                1,
                None
            )
            .is_err()
        );
    }
}
