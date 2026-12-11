//! OpenRouter text extraction requests and code-point span validation.
use super::{
    AnswerViolation, ClientConfig, DecisionsError, RequestViolation, Usage, client, response,
};
use crate::{driver::httpturn::StreamingHttpTransport, utilities::typesafe::unique_map};
use noko_clock::Clock;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use tokio_util::sync::CancellationToken;

pub type FieldKey = String;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExtractionRequest {
    pub model: String,
    pub state: String,
    #[serde(deserialize_with = "unique_map")]
    pub fields: BTreeMap<FieldKey, Field>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase", deny_unknown_fields)]
pub enum Field {
    Text {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        instructions: Option<Value>,
    },
    List {
        items: ExtractionItem,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        instructions: Option<Value>,
    },
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ExtractionItem {
    Text,
    Number,
    Date,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ExtractionResult {
    #[serde(default)]
    pub id: Option<String>,
    pub model: String,
    #[serde(deserialize_with = "unique_map")]
    pub answers: BTreeMap<FieldKey, ExtractionAnswer>,
    pub usage: Usage,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum ExtractionAnswer {
    Text {
        value: Option<String>,
        span: Option<[usize; 2]>,
    },
    List {
        #[serde(rename = "value", alias = "values")]
        values: Option<Vec<String>>,
        spans: Option<Vec<Option<[usize; 2]>>>,
    },
    Refusal,
}

/// Validate an extraction request before dispatch.
pub fn validate_extraction(req: &ExtractionRequest) -> Result<(), RequestViolation> {
    if req.model.trim().is_empty() || req.state.trim().is_empty() || req.fields.is_empty() {
        return Err(RequestViolation::MissingRequired);
    }
    if req.fields.len() > 128 {
        return Err(RequestViolation::TooLarge);
    }
    for key in req.fields.keys() {
        if key.is_empty()
            || key.len() > 64
            || !key
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
        {
            return Err(RequestViolation::InvalidKey);
        }
    }
    if (req.model.starts_with("perplexity/") || req.model.starts_with("~perplexity/"))
        && req.fields.values().any(|field| {
            matches!(
                field,
                Field::List {
                    items: ExtractionItem::Number | ExtractionItem::Date,
                    ..
                }
            )
        })
    {
        return Err(RequestViolation::UnsupportedQuestion);
    }
    let value = serde_json::to_value(req).map_err(|_| RequestViolation::TooLarge)?;
    let mut stack = vec![(&value, 0usize)];
    while let Some((value, depth)) = stack.pop() {
        if depth > 64 {
            return Err(RequestViolation::Depth);
        }
        match value {
            Value::Array(items) => stack.extend(items.iter().map(|v| (v, depth + 1))),
            Value::Object(items) => stack.extend(items.values().map(|v| (v, depth + 1))),
            _ => {}
        }
    }
    Ok(())
}

/// Verify all supplied spans against Unicode scalar values in the input text.
pub fn validate_spans(state: &str, result: &ExtractionResult) -> Result<(), AnswerViolation> {
    let chars: Vec<char> = state.chars().collect();
    let valid = |value: &str, [start, end]: [usize; 2]| {
        start <= end && end <= chars.len() && chars[start..end].iter().copied().eq(value.chars())
    };
    for answer in result.answers.values() {
        let ok = match answer {
            ExtractionAnswer::Text { value, span } => value
                .as_ref()
                .is_none_or(|value| span.is_some_and(|span| valid(value, span))),
            ExtractionAnswer::List { values, spans } => values.as_ref().is_none_or(|values| {
                spans.as_ref().is_some_and(|spans| {
                    values.len() == spans.len()
                        && values
                            .iter()
                            .zip(spans)
                            .all(|(v, s)| s.is_none_or(|span| valid(v, span)))
                })
            }),
            ExtractionAnswer::Refusal => true,
        };
        if !ok {
            return Err(AnswerViolation::InvalidAnswer);
        }
    }
    Ok(())
}

/// Send an extraction request using the shared Decisions transport and retry policy.
pub async fn extract(
    mut req: ExtractionRequest,
    config: &ClientConfig,
    transport: &dyn StreamingHttpTransport,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<ExtractionResult, DecisionsError> {
    validate_extraction(&req).map_err(DecisionsError::InvalidRequest)?;
    // Request bytes must not depend on `serde_json/preserve_order`.
    for field in req.fields.values_mut() {
        let (Field::Text { instructions } | Field::List { instructions, .. }) = field;
        if let Some(instructions) = instructions {
            instructions.sort_all_objects();
        }
    }
    let body = client::post(&req, "extractions", config, transport, clock, cancel).await?;
    decode_extraction_response(&body, &req)
}

/// Decode and validate an extraction response against its request.
pub fn decode_extraction_response(
    body: &[u8],
    req: &ExtractionRequest,
) -> Result<ExtractionResult, DecisionsError> {
    if body.len() > 8 * 1024 * 1024 {
        return Err(DecisionsError::Protocol(AnswerViolation::Decode));
    }
    let result: ExtractionResult = serde_json::from_slice(body)
        .map_err(|_| DecisionsError::Protocol(AnswerViolation::Decode))?;
    if !response::matches_model(&req.model, &result.model) {
        return Err(DecisionsError::Protocol(AnswerViolation::Model));
    }
    if result.answers.len() != req.fields.len()
        || req
            .fields
            .keys()
            .any(|key| !result.answers.contains_key(key))
    {
        return Err(DecisionsError::Protocol(AnswerViolation::Keys));
    }
    if result
        .usage
        .cost
        .is_some_and(|cost| !cost.is_finite() || cost < 0.0)
    {
        return Err(DecisionsError::Protocol(AnswerViolation::Metadata));
    }
    for (key, field) in &req.fields {
        let answer = &result.answers[key];
        if !matches!(
            (field, answer),
            (_, ExtractionAnswer::Refusal)
                | (Field::Text { .. }, ExtractionAnswer::Text { .. })
                | (Field::List { .. }, ExtractionAnswer::List { .. })
        ) {
            return Err(DecisionsError::Protocol(AnswerViolation::InvalidAnswer));
        }
    }
    validate_spans(&req.state, &result).map_err(DecisionsError::Protocol)?;
    let keys: Vec<_> = result
        .answers
        .iter()
        .filter_map(|(key, answer)| {
            matches!(answer, ExtractionAnswer::Refusal).then_some(key.clone())
        })
        .collect();
    if !keys.is_empty() {
        return Err(DecisionsError::Refused { keys });
    }
    Ok(result)
}
