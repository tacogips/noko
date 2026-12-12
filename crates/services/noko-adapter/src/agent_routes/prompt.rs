//! Prompt and system-prompt composition for agent steps, following Riela.
//!
//! Noko keeps no memory backing for prompts, so `availableMemories` and
//! `memoryCommandHelp` take the forms Riela renders when no memory is declared.

use std::sync::LazyLock;

use noko_runner::prompt_guard::{DEFAULT_PROMPT_MAX_BYTES, prompt_bytes};
use noko_session::AdapterError;
use regex::{Captures, Regex};
use serde_json::{Map, Value, json};

/// Workflow and step facts available to the prompts of one agent step.
#[derive(Debug, Clone, Default)]
pub struct StepPromptContext {
    pub workflow_id: String,
    pub workflow_description: String,
    pub step_id: String,
    /// The authored step role; empty means `task`.
    pub node_kind: String,
    /// `prompts.workerSystemPromptTemplate` of the workflow.
    pub worker_system_prompt_template: Option<String>,
    /// Another step of the workflow reuses this step's vendor session.
    pub session_consumed: bool,
}

/// Fully rendered prompts of one dispatch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Composed {
    pub prompt: String,
    pub system_prompt: Option<String>,
}

static PLACEHOLDER: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"\{\{\s*([a-zA-Z0-9_.-]+)\s*\}\}").ok());

/// Render `{{ path }}` placeholders; an unknown path renders empty.
pub(crate) fn render(
    template: &str,
    variables: &Map<String, Value>,
) -> Result<String, AdapterError> {
    let regex = PLACEHOLDER
        .as_ref()
        .ok_or_else(|| AdapterError("agent template pattern unavailable".into()))?;
    Ok(regex
        .replace_all(template, |captures: &Captures<'_>| {
            let mut keys = captures[1].split('.').filter(|key| !key.is_empty());
            let first = keys.next().and_then(|key| variables.get(key));
            keys.fold(first, |value, key| value.and_then(|value| value.get(key)))
                .map(format_value)
                .unwrap_or_default()
        })
        .into_owned())
}

fn format_value(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::String(text) => text.clone(),
        other => compact(other),
    }
}

/// Compact JSON with sorted object keys and integral floats without a fraction.
fn compact(value: &Value) -> String {
    match value {
        Value::Array(items) => format!(
            "[{}]",
            items.iter().map(compact).collect::<Vec<_>>().join(",")
        ),
        Value::Object(map) => {
            let mut pairs: Vec<_> = map.iter().collect();
            pairs.sort_by_key(|(key, _)| *key);
            format!(
                "{{{}}}",
                pairs
                    .into_iter()
                    .map(|(key, value)| format!(
                        "{}:{}",
                        Value::String(key.clone()),
                        compact(value)
                    ))
                    .collect::<Vec<_>>()
                    .join(",")
            )
        }
        Value::Number(number) if number.is_f64() => {
            let text = number.to_string();
            text.strip_suffix(".0").map_or(text.clone(), str::to_owned)
        }
        other => other.to_string(),
    }
}

/// Replace message payload entries that repeat a top-level runtime variable.
fn deduplicated(mut runtime: Map<String, Value>) -> Map<String, Value> {
    let top = runtime.clone();
    let Some(input) = runtime
        .get_mut("_rielaInput")
        .and_then(Value::as_object_mut)
    else {
        return runtime;
    };
    let Some(messages) = input.get_mut("messages").and_then(Value::as_array_mut) else {
        return runtime;
    };
    for message in messages.iter_mut() {
        let Some(payload) = message.get_mut("payload").and_then(Value::as_object_mut) else {
            continue;
        };
        let mut elided: Vec<String> = payload
            .iter()
            .filter(|(key, value)| top.get(*key) == Some(*value))
            .map(|(key, _)| key.clone())
            .collect();
        elided.sort();
        for key in &elided {
            payload.remove(key);
        }
        if !elided.is_empty() {
            payload.insert("$rielaElidedKeys".into(), json!(elided));
        }
    }
    let count = messages.len();
    if count > 0
        && let Some(latest) = input.get_mut("latest").and_then(Value::as_object_mut)
    {
        latest.insert(
            "payload".into(),
            json!({"$rielaSameAs": format!("/_rielaInput/messages/{}/payload", count - 1)}),
        );
    }
    runtime
}

fn object<'a>(input: Option<&'a Value>, key: &str) -> Option<&'a Map<String, Value>> {
    input
        .and_then(|input| input.get(key))
        .and_then(Value::as_object)
}

/// The authored prompt template; `prompt` takes precedence over `promptTemplate`.
fn prompt_template(payload: &Map<String, Value>) -> Result<&str, AdapterError> {
    payload
        .get("prompt")
        .or_else(|| payload.get("promptTemplate"))
        .and_then(Value::as_str)
        .filter(|text| !text.is_empty())
        .ok_or_else(|| AdapterError("agent prompt required".into()))
}

fn text<'a>(payload: &'a Map<String, Value>, key: &str) -> Result<Option<&'a str>, AdapterError> {
    match payload.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_str()
            .map(Some)
            .ok_or_else(|| AdapterError(format!("invalid agent {key}"))),
    }
}

/// Compose the prompts of one dispatch.
///
/// `input` is the runner's prompt input (`requestVariables` and
/// `resolvedInput`); it is absent while a route is being constructed.
pub(super) fn compose(
    payload: &Map<String, Value>,
    context: &StepPromptContext,
    input: Option<&Value>,
) -> Result<Composed, AdapterError> {
    let mut variables = match payload.get("variables") {
        None | Some(Value::Null) => Map::new(),
        Some(value) => value
            .as_object()
            .ok_or_else(|| AdapterError("invalid agent variables".into()))?
            .clone(),
    };
    let mut runtime = Map::new();
    for key in ["requestVariables", "resolvedInput"] {
        if let Some(values) = object(input, key) {
            variables.extend(values.clone());
            runtime.extend(values.clone());
        }
    }
    variables.insert("runtimeVariables".into(), Value::Object(runtime.clone()));
    if !context.workflow_id.is_empty() {
        variables.insert("workflowId".into(), json!(context.workflow_id));
        variables.insert(
            "workflowDescription".into(),
            json!(context.workflow_description),
        );
    }
    if !context.step_id.is_empty() {
        variables.insert("nodeId".into(), json!(context.step_id));
    }
    let node_kind = match context.node_kind.as_str() {
        "" => "task",
        kind => kind,
    };
    variables.insert("nodeKind".into(), json!(node_kind));
    variables.insert(
        "availableMemories".into(),
        json!({"workflow": [], "node": []}),
    );
    variables.insert("memoryCommandHelp".into(), json!(""));

    let rendered = |template: &str| -> Result<String, AdapterError> {
        Ok(render(template, &variables)?.trim().to_owned())
    };
    let session_start = match text(payload, "sessionStartPromptTemplate")? {
        Some(template) => rendered(template)?,
        None => String::new(),
    };
    let prompt = [session_start, rendered(prompt_template(payload)?)?]
        .into_iter()
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join("\n\n");

    let mut system = Vec::new();
    if let Some(template) = &context.worker_system_prompt_template {
        system.push(rendered(template)?);
    }
    let own = match text(payload, "systemPrompt")? {
        Some(template) => Some(template),
        None => text(payload, "systemPromptTemplate")?,
    };
    if let Some(template) = own {
        system.push(rendered(template)?);
    }
    let include_runtime = payload.get("includeRuntimeVariablesInPrompt") != Some(&json!(false));
    if include_runtime && !runtime.is_empty() {
        system.push(format!(
            "Runtime variables are available under `runtimeVariables`. Use this JSON as the authoritative runtimeVariables object:\n`$rielaElidedKeys` lists message payload keys whose values equal the top-level runtimeVariables entry of the same name; `$rielaSameAs` points to an identical payload elsewhere in this object.\n{}",
            compact(&Value::Object(deduplicated(runtime)))
        ));
    }
    if let Some(feedback) = variables
        .get("priorReviewFeedback")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|feedback| !feedback.is_empty())
    {
        system.push(format!(
            "Prior unresolved high and mid review findings for this rerun:\n{feedback}"
        ));
    }
    if let Some(schema) = payload
        .get("output")
        .and_then(|output| output.get("jsonSchema"))
    {
        // Appended after rendering: schema examples may contain literal braces.
        system.push(format!(
            "Required output contract: your output payload must be one JSON object satisfying the following authored JSON Schema.\nReturn the object directly, without Markdown fences or explanatory prose, unless the task requires routing metadata.\nWhen routing metadata is required, use {{\"when\": {{\"condition\": true}}, \"payload\": {{...}}}}; the schema applies to payload, not the routing envelope.\n{}",
            compact(schema)
        ));
    }
    let system = system
        .into_iter()
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join("\n\n");
    let budget = payload
        .get("promptMaxBytes")
        .and_then(Value::as_u64)
        .and_then(|limit| usize::try_from(limit).ok())
        .unwrap_or(DEFAULT_PROMPT_MAX_BYTES);
    let size = prompt_bytes(&system, &prompt, &prompt);
    if size > budget {
        return Err(AdapterError(format!(
            "agent prompt is {size} bytes; the limit is {budget} bytes"
        )));
    }
    Ok(Composed {
        prompt,
        system_prompt: (!system.is_empty()).then_some(system),
    })
}

/// Strict composition for a payload that arrives without workflow context.
///
/// The remote worker path receives prompts from its controller. Only static
/// scalar `variables` and `nodeKind` are substituted; any other placeholder is
/// rejected instead of being blanked.
pub(super) fn precomposed(payload: &Map<String, Value>) -> Result<Composed, AdapterError> {
    let variables = match payload.get("variables") {
        Some(value) => value
            .as_object()
            .ok_or_else(|| AdapterError("invalid agent variables".into()))?,
        None => &Map::new(),
    };
    for (name, value) in variables {
        match value {
            Value::String(value) if value.contains("{{") || value.contains("}}") => {
                return Err(AdapterError(format!(
                    "unsupported agent variables field {name}: dynamic template"
                )));
            }
            Value::String(_) | Value::Number(_) | Value::Bool(_) | Value::Null => {}
            _ => {
                return Err(AdapterError(format!(
                    "unsupported agent variables field {name}"
                )));
            }
        }
    }
    let strict = |template: &str| -> Result<String, AdapterError> {
        let mut remaining = template;
        let mut result = String::new();
        while let Some(start) = remaining.find("{{") {
            result.push_str(&remaining[..start]);
            let after = &remaining[start + 2..];
            let end = after
                .find("}}")
                .ok_or_else(|| AdapterError("invalid agent template".into()))?;
            match after[..end].trim() {
                "nodeKind" => result.push_str("task"),
                name => match variables.get(name) {
                    Some(Value::String(value)) => result.push_str(value),
                    Some(value) => result.push_str(&value.to_string()),
                    None => {
                        return Err(AdapterError(
                            "agent prompt templates require rendering".into(),
                        ));
                    }
                },
            }
            remaining = &after[end + 2..];
        }
        result.push_str(remaining);
        Ok(result)
    };
    for key in [
        "prompt",
        "promptTemplate",
        "systemPrompt",
        "systemPromptTemplate",
    ] {
        if let Some(template) = payload.get(key).and_then(Value::as_str) {
            strict(template)?;
        }
    }
    let mut prompt = strict(prompt_template(payload)?)?;
    if let Some(schema) = payload
        .get("output")
        .and_then(|output| output.get("jsonSchema"))
    {
        prompt.push_str("\nReturn only a JSON value matching this schema: ");
        let mut schema = schema.clone();
        schema.sort_all_objects();
        prompt.push_str(&schema.to_string());
    }
    let system = match text(payload, "systemPrompt")? {
        Some(system) => Some(system),
        None => text(payload, "systemPromptTemplate")?,
    };
    Ok(Composed {
        prompt,
        system_prompt: system.map(strict).transpose()?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn context() -> StepPromptContext {
        StepPromptContext {
            workflow_id: "flow".into(),
            workflow_description: "about {{literal}}".into(),
            step_id: "review".into(),
            node_kind: "worker".into(),
            worker_system_prompt_template: Some("workflow {{workflowId}}".into()),
            session_consumed: false,
        }
    }

    fn input() -> Value {
        json!({
            "requestVariables": {"workflowInput": {"b": 2.0, "a": "x/y"}},
            "resolvedInput": {
                "accepted": true,
                "_rielaInput": {
                    "latest": {"payload": {"accepted": true}},
                    "messages": [{"payload": {"accepted": true}}]
                }
            }
        })
    }

    #[test]
    fn dispatch_variables_and_blocks_follow_riela() {
        let payload = json!({
            "sessionStartPromptTemplate": "start {{nodeId}}",
            "promptTemplate": "{{ workflowInput }}|{{runtimeVariables.accepted}}|{{missing.path}}|{{availableMemories}}|{{memoryCommandHelp}}|{{workflowDescription}}|{{nodeKind}}",
            "systemPromptTemplate": "node {{nodeId}}",
            "variables": {"accepted": false, "nested": {"x": 1}},
            "output": {"jsonSchema": {"type": "object", "title": "{{nodeId}}"}}
        });
        let composed = compose(payload.as_object().unwrap(), &context(), Some(&input())).unwrap();
        assert_eq!(
            composed.prompt,
            "start review\n\n{\"a\":\"x/y\",\"b\":2}|true||{\"node\":[],\"workflow\":[]}||about {{literal}}|worker"
        );
        let system = composed.system_prompt.unwrap();
        assert!(
            system.starts_with("workflow flow\n\nnode review\n\nRuntime variables are available"),
            "{system}"
        );
        assert!(system.contains(r#""messages":[{"payload":{"$rielaElidedKeys":["accepted"]}}]"#));
        assert!(system.contains(r#""$rielaSameAs":"/_rielaInput/messages/0/payload""#));
        assert!(!system.contains("Prior unresolved"));
        assert!(
            system.ends_with(r#"{"title":"{{nodeId}}","type":"object"}"#),
            "{system}"
        );
    }

    #[test]
    fn feedback_block_and_runtime_opt_out() {
        let payload = json!({"prompt": "p", "includeRuntimeVariablesInPrompt": false});
        let input = json!({"requestVariables": {"priorReviewFeedback": " fix it "}});
        let composed = compose(
            payload.as_object().unwrap(),
            &StepPromptContext::default(),
            Some(&input),
        )
        .unwrap();
        assert_eq!(
            composed.system_prompt.as_deref(),
            Some("Prior unresolved high and mid review findings for this rerun:\nfix it")
        );
        let bare = compose(
            payload.as_object().unwrap(),
            &StepPromptContext::default(),
            None,
        )
        .unwrap();
        assert_eq!(bare.system_prompt, None);
    }

    #[test]
    fn oversized_prompt_and_missing_template_fail() {
        let payload = json!({"prompt": "abcdef", "promptMaxBytes": 3});
        let context = StepPromptContext::default();
        assert!(compose(payload.as_object().unwrap(), &context, None).is_err());
        assert!(compose(&Map::new(), &context, None).is_err());
    }

    #[test]
    fn contextless_composition_stays_strict() {
        let payload = json!({"prompt": "{{name}} {{nodeKind}}", "variables": {"name": "n"}});
        let composed = precomposed(payload.as_object().unwrap()).unwrap();
        assert_eq!(composed.prompt, "n task");
        let schema = json!({
            "prompt": "p",
            "output": {"jsonSchema": {"type": "object", "properties": {"z": {}, "a": {"minimum": 2.0}}}}
        });
        assert_eq!(
            precomposed(schema.as_object().unwrap()).unwrap().prompt,
            "p\nReturn only a JSON value matching this schema: {\"properties\":{\"a\":{\"minimum\":2.0},\"z\":{}},\"type\":\"object\"}"
        );
        let unresolved = json!({"prompt": "{{runtimeVariables}}"});
        assert!(precomposed(unresolved.as_object().unwrap()).is_err());
    }
}
