//! Native, typed System One decisions. The caller owns provider authority and policy.
use crate::{
    core::{AgentError, EnvMap},
    driver::httpturn::{HttpRequest, StreamingHttpTransport, TransportFailure},
};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use bytes::Bytes;
use http::{
    HeaderMap, HeaderValue, Method,
    header::{AUTHORIZATION, CONTENT_TYPE},
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{collections::BTreeMap, time::Duration};
use tokio_util::sync::CancellationToken;

const MAX_REQUEST: usize = 32 * 1024 * 1024;
const MAX_RESPONSE: u64 = 8 * 1024 * 1024;

/// Structured instruction/criterion values follow the provider's JSON format.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase", deny_unknown_fields)]
pub enum Question {
    Choice {
        instructions: Value,
        #[serde(deserialize_with = "unique_map")]
        criteria: BTreeMap<String, Value>,
    },
    Score {
        instructions: Value,
        criteria: Vec<Value>,
    },
    Noul {
        instructions: Value,
        #[serde(skip_serializing_if = "Option::is_none")]
        criteria: Option<NoulCriteria>,
    },
    Box {
        instructions: Value,
    },
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NoulCriteria {
    #[serde(rename = "true")]
    pub yes: Value,
    #[serde(rename = "false")]
    pub no: Value,
}
#[derive(Clone, Debug)]
pub struct ImageAsset {
    /// One of png, jpg, or jpeg.
    pub format: String,
    pub bytes: Vec<u8>,
}
/// The environment and optional endpoint are supplied by the host, never model output.
#[derive(Clone)]
pub struct Request {
    pub model: String,
    pub state: Value,
    pub questions: BTreeMap<String, Question>,
    pub assets: BTreeMap<String, ImageAsset>,
    pub env: EnvMap,
    pub api_key_env: Option<String>,
    pub base_url: Option<String>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Answer {
    Choice {
        choice: String,
        confidence: f64,
        #[serde(deserialize_with = "unique_map")]
        probabilities: BTreeMap<String, f64>,
    },
    Score {
        score: f64,
        confidence: f64,
        #[serde(deserialize_with = "unique_map")]
        legend: BTreeMap<String, Value>,
        #[serde(deserialize_with = "unique_map")]
        probabilities: BTreeMap<String, f64>,
    },
    Noul {
        noul: f64,
    },
    Box {
        #[serde(rename = "box")]
        bounds: Bounds,
        confidence: f64,
    },
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Bounds {
    pub top: f64,
    pub bottom: f64,
    pub left: f64,
    pub right: f64,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Usage {
    pub input_tokens: u64,
    pub output_tokens: u64,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ResultSet {
    pub model: String,
    #[serde(deserialize_with = "unique_map")]
    pub answers: BTreeMap<String, Answer>,
    pub usage: Option<Usage>,
}

pub(crate) fn unique_map<'de, D, V>(deserializer: D) -> Result<BTreeMap<String, V>, D::Error>
where
    D: serde::Deserializer<'de>,
    V: Deserialize<'de>,
{
    struct Visitor<V>(std::marker::PhantomData<V>);
    impl<'de, V: Deserialize<'de>> serde::de::Visitor<'de> for Visitor<V> {
        type Value = BTreeMap<String, V>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("a map with unique keys")
        }
        fn visit_map<M: serde::de::MapAccess<'de>>(
            self,
            mut map: M,
        ) -> Result<Self::Value, M::Error> {
            let mut entries = BTreeMap::new();
            while let Some((key, value)) = map.next_entry()? {
                if entries.insert(key, value).is_some() {
                    return Err(serde::de::Error::custom("duplicate map key"));
                }
            }
            Ok(entries)
        }
    }
    deserializer.deserialize_map(Visitor(std::marker::PhantomData))
}

/// Send exactly one bounded POST. Transport and status errors never include provider content.
pub async fn evaluate(
    req: Request,
    transport: &dyn StreamingHttpTransport,
    cancel: &CancellationToken,
) -> Result<ResultSet, AgentError> {
    validate_request(&req)?;
    let key = req
        .env
        .get(req.api_key_env.as_deref().unwrap_or("TYPESAFE_API_KEY"))
        .filter(|key| !key.trim().is_empty())
        .ok_or_else(|| invalid("credential required"))?;
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    let mut authorization = HeaderValue::from_str(&format!("Bearer {key}"))
        .map_err(|_| invalid("invalid credential"))?;
    authorization.set_sensitive(true);
    headers.insert(AUTHORIZATION, authorization);
    if !req.assets.is_empty()
        || req
            .questions
            .values()
            .any(|q| matches!(q, Question::Box { .. }))
    {
        headers.insert(
            "typesafe-danger-zone-images",
            HeaderValue::from_static("true"),
        );
    }
    let base = req
        .base_url
        .as_deref()
        .unwrap_or("https://api.typesafe.ai/v1");
    let mut url = super::synthesis::validate_base_url(base)
        .map_err(|_| invalid("invalid provider endpoint"))?;
    url.path_segments_mut()
        .map_err(|_| invalid("invalid provider endpoint"))?
        .pop_if_empty()
        .push("systemone");
    let asset_bytes = req
        .assets
        .values()
        .try_fold(0usize, |total, asset| total.checked_add(asset.bytes.len()))
        .ok_or_else(|| invalid("request too large"))?;
    if asset_bytes > MAX_REQUEST / 4 * 3 {
        return Err(invalid("request too large"));
    }
    let assets: BTreeMap<_, _> = req.assets.iter().map(|(id, asset)| (id, serde_json::json!({"type":"image", "format":asset.format, "data_base64":STANDARD.encode(&asset.bytes)}))).collect();
    let mut value = serde_json::json!({"model":req.model, "state":req.state, "questions":req.questions, "assets":assets});
    value.sort_all_objects();
    let body = serde_json::to_vec(&value).map_err(|_| invalid("invalid request"))?;
    if body.len() > MAX_REQUEST {
        return Err(invalid("request too large"));
    }
    if cancel.is_cancelled() {
        return Err(AgentError::Cancelled);
    }
    let send = transport.send_buffered(
        HttpRequest {
            method: Method::POST,
            url: url.to_string(),
            headers,
            body: Bytes::from(body),
            timeout: Some(Duration::from_secs(60)),
        },
        MAX_RESPONSE,
        cancel,
    );
    let response = tokio::select! {
        biased;
        () = cancel.cancelled() => return Err(AgentError::Cancelled),
        result = tokio::time::timeout(Duration::from_secs(60), send) => result.map_err(|_| AgentError::Transport { code: -32010, message: "TypeSafe transport timed out".into(), unknown_outcome: true })?,
    }.map_err(|error| match error {
            TransportFailure::Cancelled => AgentError::Cancelled,
            TransportFailure::Transport { bytes_written, .. } => AgentError::Transport {
                code: -32010,
                message: "TypeSafe transport failed".into(),
                unknown_outcome: bytes_written,
            },
            _ => AgentError::Transport {
                code: -32010,
                message: "TypeSafe transport failed".into(),
                unknown_outcome: true,
            },
        })?;
    if cancel.is_cancelled() {
        return Err(AgentError::Cancelled);
    }
    if !(200..300).contains(&response.status) {
        return Err(AgentError::Transport {
            code: -32010,
            message: format!("TypeSafe HTTP status {}", response.status),
            unknown_outcome: false,
        });
    }
    if response.body.len() as u64 > MAX_RESPONSE {
        return Err(protocol());
    }
    let result: ResultSet = serde_json::from_slice(&response.body).map_err(|_| protocol())?;
    validate_response(&req.questions, &result)?;
    Ok(result)
}

fn invalid(message: &'static str) -> AgentError {
    AgentError::InvalidParams(message.into())
}
fn protocol() -> AgentError {
    AgentError::Protocol {
        code: -32031,
        message: "invalid TypeSafe response".into(),
    }
}
fn content(value: &Value) -> bool {
    matches!(value, Value::String(s) if !s.trim().is_empty())
        || matches!(value, Value::Array(a) if !a.is_empty())
        || matches!(value, Value::Object(o) if !o.is_empty())
}
fn validate_request(req: &Request) -> Result<(), AgentError> {
    if req.model.trim().is_empty() || !content(&req.state) || req.questions.is_empty() {
        return Err(invalid("invalid TypeSafe request"));
    }
    for (id, q) in &req.questions {
        let valid = match q {
            Question::Choice {
                instructions,
                criteria,
            } => {
                content(instructions)
                    && (2..=255).contains(&criteria.len())
                    && criteria
                        .iter()
                        .all(|(k, v)| !k.trim().is_empty() && (v.is_null() || content(v)))
            }
            Question::Score {
                instructions,
                criteria,
            } => {
                content(instructions)
                    && (2..=10).contains(&criteria.len())
                    && criteria.iter().all(content)
            }
            Question::Noul {
                instructions,
                criteria,
            } => {
                content(instructions)
                    && criteria
                        .as_ref()
                        .is_none_or(|c| content(&c.yes) && content(&c.no))
            }
            Question::Box { instructions } => content(instructions) && !req.assets.is_empty(),
        };
        if id.trim().is_empty() || !valid {
            return Err(invalid("invalid TypeSafe question"));
        }
    }
    for (id, asset) in &req.assets {
        if id.trim().is_empty()
            || asset.bytes.is_empty()
            || !matches!(asset.format.as_str(), "png" | "jpg" | "jpeg")
        {
            return Err(invalid("invalid image asset"));
        }
    }
    Ok(())
}
fn probability(value: f64) -> bool {
    value.is_finite() && (0.0..=1.0).contains(&value)
}
fn distribution(values: &BTreeMap<String, f64>) -> bool {
    !values.is_empty()
        && values.values().all(|v| probability(*v))
        && (values.values().sum::<f64>() - 1.0).abs() <= (values.len() as f64 * 0.005 + 0.000_001)
}
fn validate_response(
    questions: &BTreeMap<String, Question>,
    result: &ResultSet,
) -> Result<(), AgentError> {
    if result.model.trim().is_empty() || result.answers.len() != questions.len() {
        return Err(protocol());
    }
    for (id, q) in questions {
        let a = result.answers.get(id).ok_or_else(protocol)?;
        let valid = match (q, a) {
            (
                Question::Choice { criteria, .. },
                Answer::Choice {
                    choice,
                    confidence,
                    probabilities,
                },
            ) => {
                criteria.contains_key(choice)
                    && probability(*confidence)
                    && criteria.len() == probabilities.len()
                    && criteria.keys().all(|k| probabilities.contains_key(k))
                    && distribution(probabilities)
            }
            (
                Question::Score { criteria, .. },
                Answer::Score {
                    score,
                    confidence,
                    legend,
                    probabilities,
                },
            ) => {
                score.is_finite()
                    && *score >= 0.0
                    && *score <= (criteria.len() - 1) as f64
                    && probability(*confidence)
                    && legend.len() == criteria.len()
                    && probabilities.len() == criteria.len()
                    && (0..criteria.len()).all(|i| {
                        legend.contains_key(&i.to_string())
                            && probabilities.contains_key(&i.to_string())
                    })
                    && distribution(probabilities)
            }
            (Question::Noul { .. }, Answer::Noul { noul }) => probability(*noul),
            (Question::Box { .. }, Answer::Box { bounds, confidence }) => {
                probability(*confidence)
                    && [bounds.top, bounds.bottom, bounds.left, bounds.right]
                        .into_iter()
                        .all(probability)
                    && bounds.top < bounds.bottom
                    && bounds.left < bounds.right
            }
            _ => false,
        };
        if !valid {
            return Err(protocol());
        }
    }
    Ok(())
}
