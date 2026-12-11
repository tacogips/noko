use super::{
    Answer, AnswerViolation, DecisionsError, DecisionsRequest, DecisionsResult, validate_answers,
};
fn date_suffix(s: &str) -> bool {
    let bytes = s.as_bytes();
    let digits = |part: &[u8]| part.iter().all(u8::is_ascii_digit);
    match bytes.len() {
        8 => digits(bytes),
        10 => {
            bytes[4] == b'-'
                && bytes[7] == b'-'
                && digits(&bytes[..4])
                && digits(&bytes[5..7])
                && digits(&bytes[8..])
        }
        _ => false,
    }
}
pub(crate) fn matches_model(requested: &str, actual: &str) -> bool {
    if requested == actual {
        return true;
    }
    let canonical_request = requested.strip_suffix(":free").unwrap_or(requested);
    if let Some(suffix) = actual
        .strip_prefix(canonical_request)
        .and_then(|s| s.strip_prefix('-'))
        && date_suffix(suffix)
    {
        return true;
    }
    if let Some(prefix) = canonical_request
        .strip_prefix('~')
        .and_then(|s| s.strip_suffix("-latest"))
        && let Some(version) = actual
            .strip_prefix(prefix)
            .and_then(|s| s.strip_prefix("-v"))
    {
        let (ver, date) = version
            .split_once('-')
            .map_or((version, None), |(v, d)| (v, Some(d)));
        return !ver.is_empty()
            && ver.bytes().all(|b| b.is_ascii_digit() || b == b'.')
            && date.is_none_or(date_suffix);
    }
    false
}
pub fn decode_response(
    body: &[u8],
    request: &DecisionsRequest,
) -> Result<DecisionsResult, DecisionsError> {
    if body.len() > 8 * 1024 * 1024 {
        return Err(DecisionsError::Protocol(AnswerViolation::Decode));
    }
    let mut result: DecisionsResult = serde_json::from_slice(body)
        .map_err(|_| DecisionsError::Protocol(AnswerViolation::Decode))?;
    if !matches_model(&request.model, &result.model) {
        return Err(DecisionsError::Protocol(AnswerViolation::Model));
    }
    validate_answers(&request.questions, &result).map_err(DecisionsError::Protocol)?;
    let keys: Vec<_> = result
        .answers
        .iter()
        .filter_map(|(k, a)| matches!(a, Answer::Refusal).then_some(k.clone()))
        .collect();
    if !keys.is_empty() {
        return Err(DecisionsError::Refused { keys });
    }
    result.resolved_model_family = result.model.clone();
    Ok(result)
}
