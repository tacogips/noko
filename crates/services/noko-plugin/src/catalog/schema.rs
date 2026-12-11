//! Input contract for the typed decision node.

use serde_json::{Value, json};

/// Returns the JSON Schema for a built-in node when one has been published.
///
/// `noko/typesafe-decision` selects `typesafe` or `openrouter` using
/// `decisionProvider`. Omit it only when exactly one decision service is
/// configured. `provider` is a separate OpenRouter routing preferences object
/// forwarded upstream; it does not select the decision service.
#[must_use]
pub fn builtin_input_schema(workflow_id: &str) -> Option<Value> {
    (workflow_id == "noko/typesafe-decision").then(|| json!({
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "title": "Typed decision node input",
        "description": super::data::TYPED_DECISION_DESCRIPTION,
        "type": "object",
        "required": ["model", "state"],
        "if": {"properties": {"decisionProvider": {"const": "typesafe"}}, "required": ["decisionProvider"]},
        "then": {
            "not": {"required": ["provider"]},
            "properties": {
                "route": {"const": "decisions"},
                "questions": {"additionalProperties": {
                    "if": {"properties": {"type": {"const": "noul"}}, "required": ["type"]},
                    "then": {"required": ["instructions"]}
                }}
            }
        },
        "oneOf": [
            {"properties": {"route": {"const": "decisions"}}, "required": ["questions"]},
            {"properties": {"route": {"const": "extractions"}}, "required": ["route", "fields"]}
        ],
        "properties": {
            "route": {"enum": ["decisions", "extractions"]},
            "fields": {"type": "object", "minProperties": 1, "additionalProperties": {"type": "object"}},
            "decisionProvider": {"enum": ["typesafe", "openrouter"]},
            "provider": {"type": "object", "description": "OpenRouter routing preferences, forwarded upstream."},
            "model": {"type": "string", "minLength": 1},
            "state": {"oneOf": [
                {"type": "string"}, {"type": "object"},
                {"type": "array", "items": {"oneOf": [
                    {"type": "string"},
                    {"type": "object", "required": ["type", "image_url"], "additionalProperties": false,
                     "properties": {"type": {"const": "image_url"}, "image_url": {"type": "object", "required": ["url"], "additionalProperties": false, "properties": {"url": {"type": "string"}}}}}
                ]}}
            ]},
            "questions": {"type": "object", "minProperties": 1,
                "additionalProperties": {"oneOf": [
                    {"type": "object", "required": ["type"], "anyOf": [{"required": ["instructions"]}, {"required": ["criteria"]}], "additionalProperties": false, "properties": {"type": {"const": "noul"}, "instructions": {}, "criteria": {"type": "object", "required": ["true", "false"], "additionalProperties": false, "properties": {"true": {}, "false": {}}}}},
                    {"type": "object", "required": ["type", "criteria"], "additionalProperties": false, "properties": {"type": {"const": "choice"}, "instructions": {}, "criteria": {"type": "object", "minProperties": 2}}},
                    {"type": "object", "required": ["type", "criteria"], "additionalProperties": false, "properties": {"type": {"const": "score"}, "instructions": {}, "criteria": {"type": "array", "minItems": 1}}},
                    {"type": "object", "required": ["type", "instructions"], "additionalProperties": false, "properties": {"type": {"const": "box"}, "instructions": {}}}
                ]}}
        }
    }))
}

/// Validates the published structural contract and the host-dependent selector rule.
///
/// This validates the common structure of decisions and extraction inputs. Provider-specific policy,
/// grants and authorization are still checked by the host when executing a request.
pub fn validate_decision_input(
    input: &Value,
    configured_services: usize,
) -> Result<(), &'static str> {
    let object = input.as_object().ok_or("input must be an object")?;
    match object.get("decisionProvider") {
        Some(Value::String(value)) if value == "typesafe" || value == "openrouter" => {}
        None if configured_services == 1 => {}
        _ => return Err("invalid or ambiguous decisionProvider"),
    }
    if object.get("provider").is_some_and(|v| !v.is_object()) {
        return Err("provider must be an object");
    }
    let typesafe = object.get("decisionProvider").and_then(Value::as_str) == Some("typesafe");
    if typesafe
        && (object.contains_key("provider")
            || object.get("route").is_some_and(|v| v != "decisions"))
    {
        return Err("unsupported TypeSafe routing");
    }
    if !object
        .get("model")
        .and_then(Value::as_str)
        .is_some_and(|s| !s.is_empty())
    {
        return Err("model must be a non-empty string");
    }
    let state_ok = match object.get("state") {
        Some(Value::String(_) | Value::Object(_)) => true,
        Some(Value::Array(parts)) => parts.iter().all(|part| {
            if part.is_string() {
                return true;
            }
            let Some(image) = part.as_object() else {
                return false;
            };
            image.len() == 2
                && image.get("type").and_then(Value::as_str) == Some("image_url")
                && image
                    .get("image_url")
                    .and_then(Value::as_object)
                    .is_some_and(|url| {
                        url.len() == 1 && url.get("url").is_some_and(Value::is_string)
                    })
        }),
        _ => false,
    };
    if !state_ok {
        return Err("invalid state");
    }
    match object.get("route") {
        Some(Value::String(route)) if route == "extractions" => {
            return object
                .get("fields")
                .and_then(Value::as_object)
                .filter(|fields| !fields.is_empty() && fields.values().all(Value::is_object))
                .map(|_| ())
                .ok_or("fields must be a non-empty map of objects");
        }
        None => {}
        Some(Value::String(route)) if route == "decisions" => {}
        _ => return Err("invalid route"),
    }
    let questions = object
        .get("questions")
        .and_then(Value::as_object)
        .filter(|q| !q.is_empty())
        .ok_or("questions must be a non-empty map")?;
    for question in questions.values() {
        let q = question.as_object().ok_or("question must be an object")?;
        let kind = q
            .get("type")
            .and_then(Value::as_str)
            .ok_or("question type is required")?;
        let valid = match kind {
            "noul" => {
                q.keys()
                    .all(|k| matches!(k.as_str(), "type" | "instructions" | "criteria"))
                    && (q.contains_key("instructions") || q.contains_key("criteria"))
                    && (!typesafe || q.contains_key("instructions"))
                    && q.get("criteria").is_none_or(|v| {
                        v.as_object().is_some_and(|c| {
                            c.len() == 2 && c.contains_key("true") && c.contains_key("false")
                        })
                    })
            }
            "choice" => {
                q.keys()
                    .all(|k| matches!(k.as_str(), "type" | "instructions" | "criteria"))
                    && q.get("criteria")
                        .and_then(Value::as_object)
                        .is_some_and(|c| c.len() >= 2)
            }
            "score" => {
                q.keys()
                    .all(|k| matches!(k.as_str(), "type" | "instructions" | "criteria"))
                    && q.get("criteria")
                        .and_then(Value::as_array)
                        .is_some_and(|v| !v.is_empty())
            }
            "box" => {
                q.keys()
                    .all(|k| matches!(k.as_str(), "type" | "instructions"))
                    && q.contains_key("instructions")
            }
            _ => false,
        };
        if !valid {
            return Err("invalid question");
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    // Evaluate the JSON Schema keywords used by this contract independently of
    // the hand-written admission validator, so changes to either are compared.
    fn schema_accepts(schema: &Value, input: &Value) -> bool {
        let Some(s) = schema.as_object() else {
            return true;
        };
        for key in s.keys() {
            assert!(
                matches!(
                    key.as_str(),
                    "$schema"
                        | "title"
                        | "description"
                        | "type"
                        | "const"
                        | "enum"
                        | "minLength"
                        | "minItems"
                        | "minProperties"
                        | "oneOf"
                        | "anyOf"
                        | "required"
                        | "properties"
                        | "additionalProperties"
                        | "items"
                        | "if"
                        | "then"
                        | "not"
                ),
                "unsupported schema keyword {key}"
            );
        }
        if s.get("not")
            .is_some_and(|child| schema_accepts(child, input))
            || s.get("if").is_some_and(|condition| {
                schema_accepts(condition, input)
                    && s.get("then")
                        .is_some_and(|then| !schema_accepts(then, input))
            })
        {
            return false;
        }
        if let Some(t) = s.get("type").and_then(Value::as_str) {
            let valid = match t {
                "object" => input.is_object(),
                "array" => input.is_array(),
                "string" => input.is_string(),
                _ => panic!("unsupported schema type {t}"),
            };
            if !valid {
                return false;
            }
        }
        if s.get("const").is_some_and(|v| v != input)
            || s.get("enum")
                .and_then(Value::as_array)
                .is_some_and(|v| !v.contains(input))
            || s.get("minLength").and_then(Value::as_u64).is_some_and(|n| {
                input
                    .as_str()
                    .is_some_and(|v| v.chars().count() < n as usize)
            })
            || s.get("minItems")
                .and_then(Value::as_u64)
                .is_some_and(|n| input.as_array().is_some_and(|v| v.len() < n as usize))
            || s.get("minProperties")
                .and_then(Value::as_u64)
                .is_some_and(|n| input.as_object().is_some_and(|v| v.len() < n as usize))
        {
            return false;
        }
        if s.get("oneOf").and_then(Value::as_array).is_some_and(|v| {
            v.iter()
                .filter(|child| schema_accepts(child, input))
                .count()
                != 1
        }) || s
            .get("anyOf")
            .and_then(Value::as_array)
            .is_some_and(|v| !v.iter().any(|child| schema_accepts(child, input)))
        {
            return false;
        }
        if let Some(object) = input.as_object() {
            if s.get("required")
                .and_then(Value::as_array)
                .is_some_and(|keys| {
                    keys.iter()
                        .any(|k| !object.contains_key(k.as_str().unwrap()))
                })
            {
                return false;
            }
            let properties = s.get("properties").and_then(Value::as_object);
            for (key, value) in object {
                if let Some(child) = properties.and_then(|p| p.get(key)) {
                    if !schema_accepts(child, value) {
                        return false;
                    }
                } else if let Some(extra) = s.get("additionalProperties")
                    && (extra == &Value::Bool(false) || !schema_accepts(extra, value))
                {
                    return false;
                }
            }
        }
        if let (Some(items), Some(array)) = (s.get("items"), input.as_array())
            && array.iter().any(|item| !schema_accepts(items, item))
        {
            return false;
        }
        true
    }

    #[test]
    fn decision_schema_matches_admission_examples() {
        let schema = builtin_input_schema("noko/typesafe-decision").unwrap();
        let base = json!({"decisionProvider":"openrouter", "model":"m", "state":"s", "questions":{"q":{"type":"noul", "instructions":"i"}}});
        let mut cases = vec![base.clone()];
        for (key, value) in [
            ("model", json!("")),
            ("state", json!(null)),
            ("provider", json!("bad")),
            ("decisionProvider", json!("bad")),
            ("route", json!("invalid")),
            ("questions", json!({})),
            ("questions", json!({"q":{"type":"noul"}})),
            (
                "questions",
                json!({"q":{"type":"choice", "criteria":{"a":"A", "b":"B"}}}),
            ),
            ("questions", json!({"q":{"type":"score", "criteria":[]}})),
            (
                "questions",
                json!({"q":{"type":"box", "instructions":"i", "extra":true}}),
            ),
        ] {
            let mut value_case = base.clone();
            value_case[key] = value;
            cases.push(value_case);
        }
        cases.push(json!({"decisionProvider":"openrouter", "model":"m", "state":"s", "route":"extractions", "fields":{"x":{"type":"text"}}}));
        for (case, expected) in [
            (
                json!({"decisionProvider":"typesafe", "model":"m", "state":"s", "questions":{"q":{"type":"noul", "instructions":"i"}}}),
                true,
            ),
            (
                json!({"decisionProvider":"typesafe", "model":"m", "state":"s", "questions":{"q":{"type":"noul", "criteria":{"true":"yes", "false":"no"}}}}),
                false,
            ),
            (
                json!({"decisionProvider":"typesafe", "model":"m", "state":"s", "provider":{}, "questions":{"q":{"type":"noul", "instructions":"i"}}}),
                false,
            ),
            (
                json!({"decisionProvider":"typesafe", "model":"m", "state":"s", "route":"extractions", "fields":{"x":{"type":"text"}}}),
                false,
            ),
        ] {
            assert_eq!(schema_accepts(&schema, &case), expected, "{case}");
            assert_eq!(
                validate_decision_input(&case, 2).is_ok(),
                expected,
                "{case}"
            );
            cases.push(case);
        }
        for case in cases {
            assert_eq!(
                schema_accepts(&schema, &case),
                validate_decision_input(&case, 2).is_ok(),
                "{case}"
            );
        }
    }

    #[test]
    fn decision_schema_and_validation_cover_selector_and_payload() {
        let schema = builtin_input_schema("noko/typesafe-decision").unwrap();
        assert_eq!(
            schema["properties"]["decisionProvider"]["enum"],
            json!(["typesafe", "openrouter"])
        );
        assert!(builtin_input_schema("noko/other").is_none());
        let description = super::super::builtin_node_description("noko/typesafe-decision").unwrap();
        assert!(description.contains("decisionProvider"));
        assert!(description.contains("provider"));
        assert!(
            schema["description"]
                .as_str()
                .unwrap()
                .contains("host fills")
        );
        assert!(
            schema["description"]
                .as_str()
                .unwrap()
                .contains("TypeSafe restrictions")
        );
        let valid = json!({"model":"example", "state":"text", "questions":{"q":{"type":"noul", "instructions":"Decide"}}, "provider":{"order":["example"]}});
        assert!(validate_decision_input(&valid, 1).is_ok());
        assert!(validate_decision_input(&valid, 2).is_err());
        let mut selected = valid.clone();
        selected["decisionProvider"] = json!("openrouter");
        assert!(validate_decision_input(&selected, 2).is_ok());
        for (field, invalid) in [
            ("decisionProvider", json!("other")),
            ("provider", json!("bad")),
            ("model", json!(3)),
            ("state", json!(null)),
            ("questions", json!({"q":{"type":"score", "criteria":[]}})),
            ("questions", json!({"q":{"type":"noul"}})),
            (
                "questions",
                json!({"q":{"type":"choice", "criteria":{"one":"One"}}}),
            ),
        ] {
            let mut bad = selected.clone();
            bad[field] = invalid;
            assert!(validate_decision_input(&bad, 2).is_err(), "{field}");
        }
        let extraction = json!({"route":"extractions", "model":"perplexity/pplx-decider-v1.3", "state":"fixture", "fields":{"field":{"type":"text"}}});
        assert!(validate_decision_input(&extraction, 1).is_ok());
        assert_eq!(schema["oneOf"][1]["required"], json!(["route", "fields"]));
        assert_eq!(
            schema["properties"]["questions"]["additionalProperties"]["oneOf"][1]["properties"]["criteria"]
                ["minProperties"],
            2
        );
    }
}
