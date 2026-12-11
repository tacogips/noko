use super::types::*;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ModelFamily {
    Perplexity,
    TypeSafeJev,
    Other,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum RequestViolation {
    #[error("missing model, state, or questions")]
    MissingRequired,
    #[error("invalid question key")]
    InvalidKey,
    #[error("JSON depth exceeded")]
    Depth,
    #[error("invalid question")]
    InvalidQuestion,
    #[error("question unsupported by model")]
    UnsupportedQuestion,
    #[error("invalid or unreferenced asset")]
    InvalidAsset,
    #[error("invalid Perplexity image or asset reference")]
    InvalidReference,
    #[error("request too large")]
    TooLarge,
    #[error("invalid request configuration")]
    InvalidConfig,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum AnswerViolation {
    #[error("answer keys do not match questions")]
    Keys,
    #[error("invalid answer")]
    InvalidAnswer,
    #[error("invalid response model")]
    Model,
    #[error("invalid usage or citation")]
    Metadata,
    #[error("invalid response body")]
    Decode,
}
fn content(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::String(s) => !s.trim().is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(m) => !m.is_empty(),
        _ => true,
    }
}
fn scan<'a>(
    root: &'a Value,
    depth: usize,
    req: &DecisionsRequest,
    family: ModelFamily,
    refs: &mut BTreeSet<&'a str>,
) -> Result<(), RequestViolation> {
    let mut stack = vec![(root, depth)];
    while let Some((value, d)) = stack.pop() {
        if d > 64 {
            return Err(RequestViolation::Depth);
        }
        match value {
            Value::String(s) => {
                if req.assets.contains_key(s) {
                    refs.insert(s);
                }
            }
            Value::Array(a) => stack.extend(a.iter().map(|v| (v, d + 1))),
            Value::Object(m) => {
                if family == ModelFamily::Perplexity
                    && m.get("type").and_then(Value::as_str) == Some("image_url")
                {
                    return Err(RequestViolation::InvalidReference);
                }
                stack.extend(m.values().map(|v| (v, d + 1)));
            }
            _ => {}
        }
    }
    Ok(())
}
pub fn validate_request(req: &DecisionsRequest) -> Result<ModelFamily, RequestViolation> {
    let family = if req.model.starts_with("perplexity/") || req.model.starts_with("~perplexity/") {
        ModelFamily::Perplexity
    } else if req.model.starts_with("typesafe/jev-") {
        ModelFamily::TypeSafeJev
    } else {
        ModelFamily::Other
    };
    if req.model.trim().is_empty()
        || req.questions.is_empty()
        || match &req.state {
            State::Text(s) => s.trim().is_empty(),
            State::Object(m) => m.is_empty(),
            State::Parts(v) => v.is_empty(),
        }
    {
        return Err(RequestViolation::MissingRequired);
    }
    if req
        .session_id
        .as_ref()
        .is_some_and(|s| s.chars().count() > 256)
        || req.user.as_ref().is_some_and(|s| s.chars().count() > 256)
    {
        return Err(RequestViolation::InvalidConfig);
    }
    let mut refs = BTreeSet::new();
    match &req.state {
        State::Text(s) => {
            if req.assets.contains_key(s) {
                refs.insert(s.as_str());
            }
        }
        State::Object(m) => {
            for v in m.values() {
                scan(v, 2, req, family, &mut refs)?;
            }
        }
        State::Parts(parts) => {
            for part in parts {
                match part {
                    StatePart::Text(s) => {
                        if req.assets.contains_key(s) {
                            refs.insert(s.as_str());
                        }
                    }
                    StatePart::Image(p) => {
                        if req.assets.contains_key(&p.image_url.url) {
                            refs.insert(&p.image_url.url);
                        }
                    }
                }
            }
        }
    }
    for (key, q) in &req.questions {
        if key.is_empty()
            || key.len() > 64
            || !key
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
        {
            return Err(RequestViolation::InvalidKey);
        }
        let mut values: Vec<&Value> = Vec::new();
        match q {
            Question::Noul {
                instructions,
                criteria,
            } => {
                // Perplexity rejects a bare noul. Other providers' behavior is unknown,
                // so use the same conservative contract for every model family.
                if (instructions.is_none() && criteria.is_none())
                    || instructions.as_ref().is_some_and(|v| !content(v))
                    || criteria
                        .as_ref()
                        .is_some_and(|c| c.yes.is_null() || c.no.is_null())
                {
                    return Err(RequestViolation::InvalidQuestion);
                }
                values.extend(instructions);
                if let Some(c) = criteria {
                    values.push(&c.yes);
                    values.push(&c.no);
                }
            }
            Question::Choice {
                criteria,
                instructions,
            } => {
                if criteria.len() < 2
                    || criteria
                        .iter()
                        .any(|(k, v)| k.trim().is_empty() || v.is_null())
                {
                    return Err(RequestViolation::InvalidQuestion);
                }
                values.extend(criteria.values());
                values.extend(instructions);
            }
            Question::Score {
                criteria,
                instructions,
            } => {
                if criteria.is_empty() || criteria.iter().any(|v| !content(v)) {
                    return Err(RequestViolation::InvalidQuestion);
                }
                values.extend(criteria);
                values.extend(instructions);
            }
            Question::Box { instructions } => {
                if family != ModelFamily::TypeSafeJev {
                    return Err(RequestViolation::UnsupportedQuestion);
                }
                if !content(instructions) {
                    return Err(RequestViolation::InvalidQuestion);
                }
                values.push(instructions);
            }
        }
        for v in values {
            scan(v, 1, req, family, &mut refs)?;
        }
    }
    for (key, a) in &req.assets {
        if key.is_empty()
            || !refs.contains(key.as_str())
            || !matches!(a.format.as_str(), "png" | "jpg" | "jpeg")
            || a.data_base64.is_empty()
            || STANDARD.decode(&a.data_base64).is_err()
        {
            return Err(RequestViolation::InvalidAsset);
        }
    }
    for v in [&req.provider, &req.trace].into_iter().flatten() {
        scan(v, 1, req, ModelFamily::Other, &mut BTreeSet::new())?;
    }
    if req
        .provider
        .as_ref()
        .is_some_and(|v| serde_json::to_vec(v).map_or(true, |bytes| bytes.len() > 1024 * 1024))
    {
        return Err(RequestViolation::TooLarge);
    }
    if serde_json::to_vec(req).map_or(true, |v| v.len() > 32 * 1024 * 1024) {
        return Err(RequestViolation::TooLarge);
    }
    Ok(family)
}
fn probability(v: f64) -> bool {
    v.is_finite() && (0.0..=1.0).contains(&v)
}
fn distribution(m: &BTreeMap<String, f64>) -> bool {
    !m.is_empty()
        && m.values().copied().all(probability)
        && (m.values().sum::<f64>() - 1.0).abs() <= m.len() as f64 * 0.005 + 0.000001
}
fn index(k: &str, n: usize) -> bool {
    k.parse::<usize>()
        .ok()
        .is_some_and(|i| i < n && i.to_string() == k)
}
pub fn validate_answers(
    questions: &BTreeMap<String, Question>,
    result: &DecisionsResult,
) -> Result<(), AnswerViolation> {
    if result.answers.len() != questions.len()
        || questions.keys().any(|k| !result.answers.contains_key(k))
    {
        return Err(AnswerViolation::Keys);
    }
    if result.usage.cost.is_some_and(|v| !v.is_finite() || v < 0.0)
        || result
            .annotations
            .iter()
            .any(|a| a.kind != "url_citation" || url::Url::parse(&a.url_citation.url).is_err())
    {
        return Err(AnswerViolation::Metadata);
    }
    for (k, q) in questions {
        let Some(a) = result.answers.get(k) else {
            return Err(AnswerViolation::Keys);
        };
        let ok = match (q, a) {
            (_, Answer::Refusal) => true,
            (Question::Noul { .. }, Answer::Noul { noul, confidence }) => {
                probability(*noul) && confidence.is_none_or(probability)
            }
            (
                Question::Choice { criteria, .. },
                Answer::Choice {
                    choice,
                    probabilities,
                    confidence,
                },
            ) => {
                criteria.contains_key(choice)
                    && confidence.is_none_or(probability)
                    && probabilities.as_ref().is_none_or(|p| {
                        p.keys().all(|k| criteria.contains_key(k)) && distribution(p)
                    })
            }
            (
                Question::Score { criteria, .. },
                Answer::Score {
                    score,
                    probabilities,
                    legend,
                    confidence,
                },
            ) => {
                !criteria.is_empty()
                    && score.is_finite()
                    && *score >= 0.0
                    && *score <= (criteria.len() - 1) as f64
                    && confidence.is_none_or(probability)
                    && probabilities.as_ref().is_none_or(|p| {
                        p.keys().all(|k| index(k, criteria.len())) && distribution(p)
                    })
                    && legend
                        .as_ref()
                        .is_none_or(|l| l.keys().all(|k| index(k, criteria.len())))
            }
            (Question::Box { .. }, Answer::Box { bounds, confidence }) => {
                [bounds.top, bounds.bottom, bounds.left, bounds.right]
                    .into_iter()
                    .all(probability)
                    && bounds.top < bounds.bottom
                    && bounds.left < bounds.right
                    && confidence.is_none_or(probability)
            }
            _ => false,
        };
        if !ok {
            return Err(AnswerViolation::InvalidAnswer);
        }
    }
    Ok(())
}
