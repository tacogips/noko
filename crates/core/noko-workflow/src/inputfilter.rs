//! Injected JavaScript evaluation for workflow input filters.

use noko_jsengine::{BoaFilterEngine, JsFilterEngine};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use thiserror::Error;
use tokio_util::sync::CancellationToken;

/// Input-filter evaluation failure.
#[derive(Debug, Error)]
pub enum FilterError {
    #[error("filter input must be an object")]
    InputNotObject,
    #[error("JavaScript filter failed: {0}")]
    JavaScript(#[from] noko_jsengine::JsError),
    #[error("invalid filter input: {0}")]
    InvalidInput(String),
}

/// Evaluate a filter without granting it filesystem or process access.
pub trait JsEvaluator: Send + Sync {
    fn evaluate(&self, expression: &str, input: &Value) -> Result<bool, FilterError>;
}

fn default_language() -> String {
    "javascript".into()
}

/// Authored workflow input filter.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct InputFilter {
    pub kind: String,
    #[serde(default = "default_language")]
    pub language: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expression: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub builtin: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config: Option<serde_json::Map<String, Value>>,
}

/// An evaluation issue tied to the filter's position.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FilterIssue {
    pub index: usize,
    pub message: String,
}

/// Ordered filter evaluation result.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FilterOutcome {
    pub should_run: bool,
    pub matched_filter_index: Option<usize>,
    pub issues: Vec<FilterIssue>,
}

/// Validate the supported filter variant before execution.
pub fn validate_input_filter(filter: &InputFilter) -> Result<(), FilterError> {
    if filter.kind != "telegram" {
        return Err(FilterError::InvalidInput(
            "unsupported input filter kind".into(),
        ));
    }
    if filter.language != "javascript" {
        return Err(FilterError::InvalidInput(
            "unsupported input filter language".into(),
        ));
    }
    match (&filter.builtin, &filter.expression) {
        (Some(name), None) if name == "mention-responder" => Ok(()),
        (None, Some(expression)) if !expression.trim().is_empty() => Ok(()),
        _ => Err(FilterError::InvalidInput(
            "expected one supported builtin or nonblank expression".into(),
        )),
    }
}

fn object_or_empty(value: Option<&Value>) -> Value {
    value
        .filter(|value| value.is_object())
        .cloned()
        .unwrap_or_else(|| serde_json::json!({}))
}

fn telegram_root(input: &Value) -> Result<(Value, Value, Value), FilterError> {
    let workflow = object_or_empty(input.get("workflowInput"));
    let event = object_or_empty(input.get("event"));
    let event_input = event
        .get("input")
        .filter(|value| value.is_object())
        .cloned()
        .unwrap_or_else(|| workflow.clone());
    let payload = object_or_empty(event_input.get("payload"));
    if ![&event, &event_input, &payload]
        .iter()
        .any(|value| value.get("provider").and_then(Value::as_str) == Some("telegram"))
    {
        return Err(FilterError::InvalidInput(
            "event input is not a telegram event".into(),
        ));
    }
    let actor = event
        .get("actor")
        .filter(|value| value.is_object())
        .or_else(|| payload.get("actor").filter(|value| value.is_object()))
        .cloned()
        .unwrap_or_else(|| serde_json::json!({}));
    let conversation = event
        .get("conversation")
        .filter(|value| value.is_object())
        .or_else(|| {
            payload
                .get("conversation")
                .filter(|value| value.is_object())
        })
        .or_else(|| event.get("chat").filter(|value| value.is_object()))
        .cloned()
        .unwrap_or_else(|| serde_json::json!({}));
    let chat = event
        .get("chat")
        .filter(|value| value.is_object())
        .cloned()
        .unwrap_or_else(|| conversation.clone());
    let event_message = object_or_empty(event.get("message"));
    let mut message = serde_json::Map::new();
    for (key, default) in [
        ("text", serde_json::json!("")),
        ("attachments", serde_json::json!([])),
        ("imagePaths", serde_json::json!([])),
        ("attachmentText", serde_json::json!("")),
    ] {
        let value = [&event_input, &payload, &event_message]
            .iter()
            .find_map(|value| value.get(key))
            .cloned()
            .unwrap_or(default);
        message.insert(key.into(), value);
    }
    if let Some(thread) = conversation.get("threadId") {
        message.insert("threadId".into(), thread.clone());
    }
    let root = serde_json::json!({"sourceId": event.get("sourceId").cloned().unwrap_or(serde_json::json!("")), "eventId": event.get("eventId").cloned().unwrap_or(serde_json::json!("")), "actor":actor, "conversation":conversation, "chat":chat, "message":message, "input":event_input});
    Ok((workflow, event, root))
}

fn alias_matches(alias: &str, text: &str, explicit_only: bool) -> bool {
    let alias = alias.trim();
    if explicit_only && !alias.starts_with('@') {
        return false;
    }
    let alias = alias.strip_prefix('@').unwrap_or(alias).to_lowercase();
    if alias.is_empty() {
        return false;
    }
    let text = text.to_lowercase();
    for (index, _) in text.match_indices(&alias) {
        let before = text[..index].chars().next_back();
        let after = text[index + alias.len()..].chars().next();
        if after.is_some_and(|c| c.is_ascii_alphanumeric() || c == '_') {
            continue;
        }
        let has_at = before == Some('@');
        if explicit_only && !has_at {
            continue;
        }
        let prefix = if has_at {
            text[..index - 1].chars().next_back()
        } else {
            before
        };
        if prefix.is_none_or(|c| !(c.is_ascii_alphanumeric() || c == '_' || c == '@')) {
            return true;
        }
    }
    false
}

fn mention_responder(filter: &InputFilter, telegram: &Value) -> bool {
    let empty = serde_json::Map::new();
    let config = filter.config.as_ref().unwrap_or(&empty);
    let text = telegram
        .pointer("/message/text")
        .and_then(Value::as_str)
        .unwrap_or("");
    let normalized = |value: &str| {
        let value = value.trim();
        value.strip_prefix('@').unwrap_or(value).to_lowercase()
    };
    let actor = normalized(
        telegram
            .pointer("/actor/username")
            .and_then(Value::as_str)
            .unwrap_or(""),
    );
    let values = |key: &str| -> Vec<&str> {
        config
            .get(key)
            .and_then(Value::as_array)
            .map(|items| items.iter().filter_map(Value::as_str).collect())
            .unwrap_or_default()
    };
    if !actor.is_empty()
        && values("selfUsernames")
            .iter()
            .any(|value| normalized(value) == actor)
    {
        return false;
    }
    let aliases = values("aliases");
    if aliases.iter().any(|alias| alias_matches(alias, text, true)) {
        return true;
    }
    if values("suppressedByAliases")
        .iter()
        .any(|alias| alias_matches(alias, text, false))
    {
        return false;
    }
    if aliases
        .iter()
        .any(|alias| alias_matches(alias, text, false))
    {
        return true;
    }
    if config.get("defaultResponder").and_then(Value::as_bool) != Some(true) {
        return false;
    }
    if telegram.pointer("/actor/isBot").and_then(Value::as_bool) == Some(true)
        && config.get("defaultForBotMessages").and_then(Value::as_bool) != Some(true)
    {
        return false;
    }
    !values("defaultSuppressedByAliases")
        .iter()
        .any(|alias| alias_matches(alias, text, false))
}

/// Evaluate filters in order; the first match permits execution and failures become issues.
pub fn evaluate_workflow_filters(
    filters: &[InputFilter],
    input: &Value,
    js: &dyn JsEvaluator,
) -> FilterOutcome {
    if filters.is_empty() {
        return FilterOutcome {
            should_run: true,
            matched_filter_index: None,
            issues: vec![],
        };
    }
    let mut issues = Vec::new();
    for (index, filter) in filters.iter().enumerate() {
        let result = validate_input_filter(filter).and_then(|()| {
            let (workflow, event, telegram) = telegram_root(input)?;
            if filter.builtin.is_some() {
                return Ok(mention_responder(filter, &telegram));
            }
            let event_input = telegram
                .get("input")
                .cloned()
                .unwrap_or_else(|| workflow.clone());
            let mut globals = serde_json::Map::from_iter([
                ("workflowInput".into(), workflow),
                ("input".into(), event_input),
                ("telegram".into(), telegram),
            ]);
            if input.get("event").is_some_and(Value::is_object) {
                globals.insert("event".into(), event);
            }
            let globals = Value::Object(globals);
            js.evaluate(filter.expression.as_deref().unwrap_or_default(), &globals)
        });
        match result {
            Ok(true) => {
                return FilterOutcome {
                    should_run: true,
                    matched_filter_index: Some(index),
                    issues,
                };
            }
            Ok(false) => {}
            Err(error) => issues.push(FilterIssue {
                index,
                message: error.to_string(),
            }),
        }
    }
    FilterOutcome {
        should_run: false,
        matched_filter_index: None,
        issues,
    }
}

/// Optional deterministic mention, channel, and JavaScript filters.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MentionChannelFilter {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mentions: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub channels: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expression: Option<String>,
}

/// Admission decision for an input filter.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FilterDecision {
    Allow,
    Skip(&'static str),
}

/// Evaluate fixed predicates first, then the caller-injected JavaScript engine.
pub fn evaluate_filter(
    filter: &MentionChannelFilter,
    input: &Value,
    js: &dyn JsEvaluator,
) -> Result<FilterDecision, FilterError> {
    if !filter.mentions.is_empty() {
        let matches = input
            .get("mentions")
            .and_then(Value::as_array)
            .is_some_and(|mentions| {
                mentions
                    .iter()
                    .filter_map(Value::as_str)
                    .any(|mention| filter.mentions.iter().any(|expected| expected == mention))
            });
        if !matches {
            return Ok(FilterDecision::Skip("mention"));
        }
    }
    if !filter.channels.is_empty() {
        let matches = input
            .get("channel")
            .and_then(Value::as_str)
            .is_some_and(|channel| filter.channels.iter().any(|expected| expected == channel));
        if !matches {
            return Ok(FilterDecision::Skip("channel"));
        }
    }
    if let Some(expression) = &filter.expression
        && !js.evaluate(expression, input)?
    {
        return Ok(FilterDecision::Skip("expression"));
    }
    Ok(FilterDecision::Allow)
}

/// Adapter using the shared bounded Boa filter engine.
#[derive(Debug, Clone, Default)]
pub struct BoaJsEvaluator {
    engine: BoaFilterEngine,
}

impl BoaJsEvaluator {
    /// Construct an adapter with an explicitly configured engine.
    #[must_use]
    pub fn new(engine: BoaFilterEngine) -> Self {
        Self { engine }
    }
}

impl JsEvaluator for BoaJsEvaluator {
    fn evaluate(&self, expression: &str, input: &Value) -> Result<bool, FilterError> {
        let variables = input.as_object().ok_or(FilterError::InputNotObject)?;
        Ok(self
            .engine
            .eval_bool(expression, variables, CancellationToken::new())?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn workflow_filters_use_or_and_record_issues() {
        let builtin: InputFilter = serde_json::from_value(json!({"kind":"telegram", "builtin":"mention-responder", "config":{"aliases":["@agent"]}})).unwrap();
        let js: InputFilter = serde_json::from_value(
            json!({"kind":"telegram", "expression":"telegram.message.text == 'hello'"}),
        )
        .unwrap();
        let invalid: InputFilter =
            serde_json::from_value(json!({"kind":"unknown", "expression":"true"})).unwrap();
        let input = json!({"event":{"provider":"telegram","input":{"text":"hello"}}});
        let outcome =
            evaluate_workflow_filters(&[invalid, builtin, js], &input, &BoaJsEvaluator::default());
        assert!(outcome.should_run);
        assert_eq!(outcome.matched_filter_index, Some(2));
        assert_eq!(outcome.issues.len(), 1);
        let mentioned = json!({"event":{"provider":"telegram","input":{"text":"hi @agent"}}});
        let builtin: InputFilter = serde_json::from_value(json!({"kind":"telegram", "builtin":"mention-responder", "config":{"aliases":["@agent"]}})).unwrap();
        assert!(
            evaluate_workflow_filters(&[builtin], &mentioned, &BoaJsEvaluator::default())
                .should_run
        );
    }
    #[test]
    fn filters_allow_skip_and_propagate_errors() {
        let engine = BoaJsEvaluator::default();
        let filter = MentionChannelFilter {
            mentions: vec!["agent".into()],
            channels: vec!["ops".into()],
            expression: Some("score > 2".into()),
        };
        assert_eq!(
            evaluate_filter(
                &filter,
                &json!({"mentions":["agent"],"channel":"ops","score":3}),
                &engine
            )
            .unwrap(),
            FilterDecision::Allow
        );
        assert_eq!(
            evaluate_filter(
                &filter,
                &json!({"mentions":[],"channel":"ops","score":3}),
                &engine
            )
            .unwrap(),
            FilterDecision::Skip("mention")
        );
        assert_eq!(
            evaluate_filter(
                &filter,
                &json!({"mentions":["agent"],"channel":"other","score":3}),
                &engine
            )
            .unwrap(),
            FilterDecision::Skip("channel")
        );
        assert_eq!(
            evaluate_filter(
                &filter,
                &json!({"mentions":["agent"],"channel":"ops","score":1}),
                &engine
            )
            .unwrap(),
            FilterDecision::Skip("expression")
        );
        let invalid = MentionChannelFilter {
            expression: Some("(".into()),
            ..Default::default()
        };
        assert!(evaluate_filter(&invalid, &json!({}), &engine).is_err());
    }

    #[test]
    fn adapter_returns_boolean_and_propagates_failures() {
        let evaluator = BoaJsEvaluator::default();
        assert!(
            evaluator
                .evaluate("score > 2", &json!({"score": 3}))
                .unwrap()
        );
        assert!(
            !evaluator
                .evaluate("score > 2", &json!({"score": 1}))
                .unwrap()
        );
        assert!(evaluator.evaluate("(", &json!({})).is_err());
        assert!(evaluator.evaluate("true", &json!(null)).is_err());
    }
}
