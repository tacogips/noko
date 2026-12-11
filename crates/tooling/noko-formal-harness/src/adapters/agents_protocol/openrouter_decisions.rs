//! Differential adapters for the OpenRouter decision validation primitives.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_ai_agents::utilities::openrouter_decisions::{
    Asset, DecisionsRequest, ExtractionAnswer, ExtractionRequest, ExtractionResult, Field,
    NoulCriteria, Question, RetryClass, State, Usage, decode_response, retry_class,
    validate_extraction, validate_request, validate_spans,
};
use serde_json::{Value, json};
use std::collections::BTreeMap;

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Agents.OpenRouterDecisions",
        function: "attemptsBounded",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-ai-agents",
            item: "noko_ai_agents::utilities::openrouter_decisions::client::evaluate",
            why: "noko_ai_agents::utilities::openrouter_decisions::client::evaluate: The production retry bound is clamped to 1..=3 and embedded in an async HTTP retry loop; exposing an arbitrary model bound requires extracting the decision and reconciling semantics.",
        }),
    },
    AdapterEntry {
        module: "Agents.OpenRouterDecisions",
        function: "validRequest",
        kind: AdapterKind::Direct {
            call: valid_request,
        },
    },
    AdapterEntry {
        module: "Agents.OpenRouterDecisions",
        function: "evaluate",
        kind: AdapterKind::Direct { call: evaluate },
    },
    AdapterEntry {
        module: "Agents.OpenRouterDecisions",
        function: "validAnswer",
        kind: AdapterKind::Direct { call: valid_answer },
    },
    AdapterEntry {
        module: "Agents.OpenRouterDecisions",
        function: "retryClass",
        kind: AdapterKind::Direct { call: retry },
    },
    AdapterEntry {
        module: "Agents.OpenRouterDecisions",
        function: "validKey",
        kind: AdapterKind::Direct { call: key },
    },
    AdapterEntry {
        module: "Agents.OpenRouterDecisions",
        function: "validSpan",
        kind: AdapterKind::Direct { call: span },
    },
];
fn keys(v: &Value, names: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, names)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn number(v: &Value) -> Result<usize, AdapterError> {
    let n = crate::canon::decode_u64(v).map_err(|e| AdapterError::Decode(e.to_string()))?;
    usize::try_from(n).map_err(|_| AdapterError::Domain("number exceeds usize".into()))
}
fn retry(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["status"])?;
    let status = u16::try_from(number(&a["status"])?)
        .map_err(|_| AdapterError::Domain("status exceeds u16".into()))?;
    Ok(json!(retry_class(status) == RetryClass::Retryable))
}
fn key(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["key"])?;
    let key = a["key"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("key".into()))?;
    let extraction = ExtractionRequest {
        model: "test/model".into(),
        state: "text".into(),
        fields: BTreeMap::from([(key.into(), Field::Text { instructions: None })]),
    };
    Ok(json!(validate_extraction(&extraction).is_ok()))
}
fn span(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["start", "stop", "state"])?;
    let start = number(&a["start"])?;
    let stop = number(&a["stop"])?;
    let state = a["state"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("state".into()))?;
    let value: String = state
        .chars()
        .skip(start)
        .take(stop.saturating_sub(start))
        .collect();
    let result = ExtractionResult {
        id: None,
        model: "test/model".into(),
        answers: BTreeMap::from([(
            "x".into(),
            ExtractionAnswer::Text {
                value: Some(value),
                span: Some([start, stop]),
            },
        )]),
        usage: Usage {
            input_tokens: 0,
            output_tokens: 0,
            cost: None,
            is_byok: None,
            input_tokens_details: None,
            cost_details: None,
        },
    };
    Ok(json!(validate_spans(state, &result).is_ok()))
}

fn question(v: &Value) -> Result<Question, AdapterError> {
    let fields = &v["fields"];
    let criteria = || -> Result<Vec<String>, AdapterError> {
        serde_json::from_value(fields["criteria"].clone())
            .map_err(|e| AdapterError::Decode(e.to_string()))
    };
    Ok(match v["kind"].as_str() {
        Some("noul") => Question::Noul {
            instructions: fields["instructions"]
                .as_bool()
                .unwrap_or(false)
                .then(|| json!("instruction")),
            criteria: fields["criteria"]
                .as_bool()
                .unwrap_or(false)
                .then(|| NoulCriteria {
                    yes: json!("yes"),
                    no: json!("no"),
                }),
        },
        Some("choice") => Question::Choice {
            criteria: criteria()?
                .into_iter()
                .map(|x| (x, json!("criterion")))
                .collect(),
            instructions: None,
        },
        Some("score") => Question::Score {
            criteria: criteria()?.into_iter().map(|x| json!(x)).collect(),
            instructions: None,
        },
        Some("box") => Question::Box {
            instructions: json!("instruction"),
        },
        _ => return Err(AdapterError::Decode("question".into())),
    })
}
fn integer(v: &Value) -> Result<f64, AdapterError> {
    Ok(
        crate::canon::decode_i64(v).map_err(|e| AdapterError::Decode(e.to_string()))? as f64
            / 1_000_000.0,
    )
}
fn wire_object(entries: impl IntoIterator<Item = (String, String)>) -> String {
    format!(
        "{{{}}}",
        entries
            .into_iter()
            .map(|(k, v)| format!("{}:{v}", json!(k)))
            .collect::<Vec<_>>()
            .join(",")
    )
}
fn pairs(v: &Value) -> Result<Vec<(String, Value)>, AdapterError> {
    v.as_array()
        .ok_or_else(|| AdapterError::Decode("pairs".into()))?
        .iter()
        .map(|entry| {
            let pair = entry
                .as_array()
                .filter(|p| p.len() == 2)
                .ok_or_else(|| AdapterError::Decode("pair".into()))?;
            Ok((
                pair[0]
                    .as_str()
                    .ok_or_else(|| AdapterError::Decode("key".into()))?
                    .to_owned(),
                pair[1].clone(),
            ))
        })
        .collect()
}
fn answer_wire(v: &Value) -> Result<String, AdapterError> {
    let f = &v["fields"];
    let probabilities = || -> Result<String, AdapterError> {
        if f["probabilities"].is_null() {
            return Ok("null".into());
        }
        let values = pairs(&f["probabilities"])?
            .into_iter()
            .map(|(k, v)| Ok((k, json!(integer(&v)?).to_string())))
            .collect::<Result<Vec<_>, AdapterError>>()?;
        Ok(wire_object(values))
    };
    Ok(match v["kind"].as_str() {
        Some("noul") => json!({"type":"noul","noul":integer(&f["value"])?}).to_string(),
        Some("choice") => format!("{{\"type\":\"choice\",\"choice\":{},\"probabilities\":{}}}", f["selected"], probabilities()?),
        Some("score") => {
            let legend = if f["legend"].is_null() { "null".into() } else {
                let xs: Vec<String> = serde_json::from_value(f["legend"].clone()).map_err(|e| AdapterError::Decode(e.to_string()))?;
                wire_object(xs.into_iter().map(|x| (x, json!("legend").to_string())))
            };
            format!("{{\"type\":\"score\",\"score\":{},\"probabilities\":{},\"legend\":{legend}}}", integer(&f["value"])?, probabilities()?)
        },
        Some("box") => json!({"type":"box","box":{"top":integer(&f["top"])? ,"bottom":integer(&f["bottom"])? ,"left":integer(&f["left"])? ,"right":integer(&f["right"])?}}).to_string(),
        Some("refusal") => json!({"type":"refusal"}).to_string(),
        _ => return Err(AdapterError::Decode("answer".into())),
    })
}
fn response_wire(model: &str, answers: Vec<(String, String)>) -> String {
    format!(
        "{{\"model\":{},\"answers\":{},\"usage\":{{\"input_tokens\":0,\"output_tokens\":0}}}}",
        json!(model),
        wire_object(answers)
    )
}
fn valid_answer(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["question", "answer"])?;
    let q = question(&a["question"])?;
    let req = DecisionsRequest {
        model: "test/model".into(),
        state: State::Text("state".into()),
        questions: BTreeMap::from([("q".into(), q)]),
        assets: BTreeMap::new(),
        provider: None,
        session_id: None,
        trace: None,
        user: None,
    };
    let body = response_wire(&req.model, vec![("q".into(), answer_wire(&a["answer"])?)]);
    Ok(json!(decode_response(body.as_bytes(), &req).is_ok()))
}
#[cfg(test)]
fn usage() -> Usage {
    Usage {
        input_tokens: 0,
        output_tokens: 0,
        cost: None,
        is_byok: None,
        input_tokens_details: None,
        cost_details: None,
    }
}

fn request(v: &Value) -> Result<Option<DecisionsRequest>, AdapterError> {
    let family = v["family"]["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("family".into()))?;
    let model = match family {
        "perplexity" => "perplexity/model",
        "typeSafeJev" => "typesafe/jev-test",
        "other" => "test/model",
        _ => return Err(AdapterError::Decode("family".into())),
    };
    let mut questions = Vec::new();
    for entry in v["questions"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("questions".into()))?
    {
        let pair = entry
            .as_array()
            .filter(|v| v.len() == 2)
            .ok_or_else(|| AdapterError::Decode("question pair".into()))?;
        let k = pair[0]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("question key".into()))?;
        questions.push((
            k.to_owned(),
            serde_json::to_value(question(&pair[1])?)
                .map_err(|e| AdapterError::Decode(e.to_string()))?
                .to_string(),
        ));
    }
    let mut state = serde_json::Map::new();
    state.insert("base".into(), json!("state"));
    for (index, node) in v["nodes"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("nodes".into()))?
        .iter()
        .enumerate()
    {
        let depth = number(&node["depth"])?;
        let image = node["imageUrl"]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode("imageUrl".into()))?;
        let reference = node["reference"].as_str();
        if !(2..=100).contains(&depth) {
            return Err(AdapterError::Domain(
                "node depth outside representable state".into(),
            ));
        }
        let mut value = if image {
            json!({"k":{"type":"image_url"}})
        } else {
            json!(reference.unwrap_or("value"))
        };
        if image && reference.is_some() {
            return Err(AdapterError::Domain("combined image and reference".into()));
        }
        for _ in 2..depth {
            value = json!([value]);
        }
        state.insert(format!("node{index}"), value);
    }
    let assets: Vec<String> = serde_json::from_value(v["assets"].clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let assets = assets
        .into_iter()
        .map(|k| {
            (
                k,
                Asset {
                    kind: None,
                    format: "png".into(),
                    data_base64: "YQ==".into(),
                },
            )
        })
        .collect();
    let req = DecisionsRequest {
        model: model.into(),
        state: State::Object(state),
        questions: BTreeMap::new(),
        assets,
        provider: None,
        session_id: None,
        trace: None,
        user: None,
    };
    let mut value = serde_json::to_value(req).map_err(|e| AdapterError::Decode(e.to_string()))?;
    value
        .as_object_mut()
        .ok_or_else(|| AdapterError::Decode("request object".into()))?
        .remove("questions");
    let prefix = value.to_string();
    let body = format!(
        "{},\"questions\":{}}}",
        &prefix[..prefix.len() - 1],
        wire_object(questions)
    );
    Ok(serde_json::from_str::<DecisionsRequest>(&body).ok())
}
fn valid_request(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["request"])?;
    Ok(json!(
        request(&a["request"])?.is_some_and(|r| validate_request(&r).is_ok())
    ))
}
fn evaluate(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["request", "answers"])?;
    let Some(req) = request(&a["request"])? else {
        return Ok(json!(false));
    };
    if validate_request(&req).is_err() {
        return Ok(json!(false));
    }
    let answers = pairs(&a["answers"])?
        .into_iter()
        .map(|(k, v)| Ok((k, answer_wire(&v)?)))
        .collect::<Result<Vec<_>, AdapterError>>()?;
    let body = response_wire(&req.model, answers);
    Ok(json!(decode_response(body.as_bytes(), &req).is_ok()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_ai_agents::utilities::openrouter_decisions::{
        Answer, DecisionsResult, validate_answers,
    };

    #[test]
    fn nonfinite_probabilities_are_rejected() {
        let questions = BTreeMap::from([(
            "q".into(),
            Question::Choice {
                criteria: BTreeMap::from([("a".into(), json!("A")), ("b".into(), json!("B"))]),
                instructions: None,
            },
        )]);
        for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            let result = DecisionsResult {
                id: None,
                model: "test/model".into(),
                resolved_model_family: String::new(),
                answers: BTreeMap::from([(
                    "q".into(),
                    Answer::Choice {
                        choice: "a".into(),
                        probabilities: Some(BTreeMap::from([("a".into(), value)])),
                        confidence: None,
                    },
                )]),
                usage: usage(),
                provider: None,
                annotations: Vec::new(),
            };
            assert!(validate_answers(&questions, &result).is_err());
        }
    }

    #[test]
    fn dated_model_from_another_vendor_is_rejected() {
        let req = DecisionsRequest {
            model: "vendor/model".into(),
            state: State::Text("state".into()),
            questions: BTreeMap::from([(
                "q".into(),
                Question::Noul {
                    instructions: Some(json!("instruction")),
                    criteria: None,
                },
            )]),
            assets: BTreeMap::new(),
            provider: None,
            session_id: None,
            trace: None,
            user: None,
        };
        let response = json!({"model":"other/model-2026-01-01","answers":{"q":{"type":"noul","noul":0.5}},"usage":{"input_tokens":0,"output_tokens":0}});
        assert!(decode_response(response.to_string().as_bytes(), &req).is_err());
    }
}
