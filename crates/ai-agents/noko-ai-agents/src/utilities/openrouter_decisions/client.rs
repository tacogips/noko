use super::{
    DecisionsError, DecisionsRequest, DecisionsResult, Question, RequestViolation, RetryClass,
    State, decode_response, retry_class, status_error, validate_request,
};
use crate::{
    core::{RetryPolicy, SecretString},
    driver::httpturn::{DispatchStage, HttpRequest, StreamingHttpTransport, TransportFailure},
};
use bytes::Bytes;
use http::{
    HeaderMap, HeaderValue, Method,
    header::{AUTHORIZATION, CONTENT_TYPE},
};
use noko_clock::Clock;
use ring::rand::SecureRandom;
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;
pub const OPENROUTER_API_BASE: &str = "https://openrouter.ai/api";
#[derive(Clone, Debug)]
pub struct ClientConfig {
    pub base_url: String,
    pub credential: SecretString,
    pub timeout: Duration,
    pub retry: RetryPolicy,
    pub allow_loopback_http: bool,
}
impl ClientConfig {
    pub fn new(credential: SecretString) -> Self {
        Self {
            base_url: OPENROUTER_API_BASE.into(),
            credential,
            timeout: Duration::from_secs(60),
            retry: RetryPolicy {
                max_attempts: 3,
                initial_delay_ms: 500,
                max_delay_ms: 8000,
            },
            allow_loopback_http: false,
        }
    }
}
fn jitter(attempt: u32, policy: RetryPolicy) -> Duration {
    let ceiling = noko_retry::cap_delay_ms(
        Some(policy.max_delay_ms.min(8000)),
        noko_retry::sat_mul_pow2_ms(policy.initial_delay_ms.min(8000), attempt),
    );
    let generator = ring::rand::SystemRandom::new();
    let mut buf = [0; 8];
    let sample = if generator.fill(&mut buf).is_ok() {
        u64::from_ne_bytes(buf) as f64 / u64::MAX as f64
    } else {
        1.0
    };
    let jitter = noko_retry::Jitter::Uniform {
        lo_bps: 0,
        hi_bps: 10000,
        sample: Arc::new(move || sample),
    };
    Duration::from_millis(noko_retry::apply_jitter_ms(ceiling, attempt, &jitter))
}
pub async fn evaluate(
    mut req: DecisionsRequest,
    config: &ClientConfig,
    transport: &dyn StreamingHttpTransport,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<DecisionsResult, DecisionsError> {
    validate_request(&req).map_err(DecisionsError::InvalidRequest)?;
    sort_request_values(&mut req);
    let body = post(&req, "decisions", config, transport, clock, cancel).await?;
    decode_response(&body, &req)
}

fn sort_request_values(req: &mut DecisionsRequest) {
    if let State::Object(map) = &mut req.state {
        let mut value = serde_json::Value::Object(std::mem::take(map));
        value.sort_all_objects();
        if let serde_json::Value::Object(sorted) = value {
            *map = sorted;
        }
    }
    for value in [&mut req.provider, &mut req.trace].into_iter().flatten() {
        value.sort_all_objects();
    }
    for question in req.questions.values_mut() {
        match question {
            Question::Noul {
                instructions,
                criteria,
            } => {
                if let Some(value) = instructions {
                    value.sort_all_objects();
                }
                if let Some(criteria) = criteria {
                    criteria.yes.sort_all_objects();
                    criteria.no.sort_all_objects();
                }
            }
            Question::Choice {
                criteria,
                instructions,
            } => {
                for value in criteria.values_mut() {
                    value.sort_all_objects();
                }
                if let Some(value) = instructions {
                    value.sort_all_objects();
                }
            }
            Question::Score {
                criteria,
                instructions,
            } => {
                for value in criteria {
                    value.sort_all_objects();
                }
                if let Some(value) = instructions {
                    value.sort_all_objects();
                }
            }
            Question::Box { instructions } => instructions.sort_all_objects(),
        }
    }
}

pub(crate) async fn post<T: serde::Serialize>(
    req: &T,
    endpoint: &str,
    config: &ClientConfig,
    transport: &dyn StreamingHttpTransport,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<Bytes, DecisionsError> {
    let mut url = super::super::synthesis::validate_base_url(&config.base_url)
        .map_err(|_| DecisionsError::InvalidRequest(RequestViolation::InvalidConfig))?;
    if url.scheme() == "http" && !config.allow_loopback_http {
        return Err(DecisionsError::InvalidRequest(
            RequestViolation::InvalidConfig,
        ));
    }
    url.path_segments_mut()
        .map_err(|_| DecisionsError::InvalidRequest(RequestViolation::InvalidConfig))?
        .pop_if_empty()
        .push("alpha")
        .push(endpoint);
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    if config.credential.expose_secret().is_empty() {
        return Err(DecisionsError::InvalidRequest(
            RequestViolation::InvalidConfig,
        ));
    }
    let mut auth = HeaderValue::from_str(&format!("Bearer {}", config.credential.expose_secret()))
        .map_err(|_| DecisionsError::InvalidRequest(RequestViolation::InvalidConfig))?;
    auth.set_sensitive(true);
    headers.insert(AUTHORIZATION, auth);
    let body = serde_json::to_vec(req)
        .map_err(|_| DecisionsError::InvalidRequest(RequestViolation::TooLarge))?;
    let http = HttpRequest {
        method: Method::POST,
        url: url.to_string(),
        headers,
        body: Bytes::from(body),
        timeout: Some(config.timeout),
    };
    let attempts = config.retry.max_attempts.clamp(1, 3);
    for attempt in 0..attempts {
        if cancel.is_cancelled() {
            return Err(DecisionsError::Cancelled);
        }
        let result = tokio::select! { biased; () = cancel.cancelled() => return Err(DecisionsError::Cancelled), r = tokio::time::timeout(config.timeout, transport.send_buffered(http.clone(),8*1024*1024,cancel)) => r };
        let delay = match result {
            Err(_) => {
                return Err(DecisionsError::Transport {
                    unknown_outcome: true,
                });
            }
            Ok(Err(TransportFailure::Cancelled)) => return Err(DecisionsError::Cancelled),
            Ok(Err(TransportFailure::BodyTooLarge { .. })) => {
                return Err(DecisionsError::Protocol(super::AnswerViolation::Decode));
            }
            Ok(Err(TransportFailure::Transport {
                stage: DispatchStage::BeforeSend,
                bytes_written: false,
                ..
            })) if attempt + 1 < attempts => jitter(attempt, config.retry),
            Ok(Err(TransportFailure::Transport { bytes_written, .. })) => {
                return Err(DecisionsError::Transport {
                    unknown_outcome: bytes_written,
                });
            }
            Ok(Err(_)) => {
                return Err(DecisionsError::Transport {
                    unknown_outcome: true,
                });
            }
            Ok(Ok(response)) => {
                if response.status == 200 {
                    return Ok(response.body.into());
                }
                if retry_class(response.status) != RetryClass::Retryable || attempt + 1 == attempts
                {
                    // Status variants deliberately discard provider envelope details.
                    return Err(status_error(response.status));
                }
                noko_httpx::parse_retry_after(
                    &response.headers,
                    clock.now(),
                    Duration::from_secs(8),
                    noko_httpx::RetryAfterAbove::ClampAbove,
                )
                .unwrap_or_else(|| jitter(attempt, config.retry))
            }
        };
        tokio::select! { biased; () = cancel.cancelled() => return Err(DecisionsError::Cancelled), () = clock.sleep(delay) => {} }
    }
    Err(DecisionsError::Transport {
        unknown_outcome: false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decisions_request_sorts_embedded_values_without_reordering_typed_fields() {
        let input = r#"{"model":"m","state":{"z":1,"a":{"z":2,"a":3}},"questions":{"a":{"type":"noul","instructions":{"z":1,"a":2},"criteria":{"true":{"z":1,"a":2},"false":{"z":3,"a":4}}},"b":{"type":"choice","criteria":{"b":{"z":1,"a":2},"a":{"z":3,"a":4}},"instructions":{"z":1,"a":2}},"c":{"type":"score","criteria":[{"z":1,"a":2},{"z":3,"a":4}],"instructions":{"z":1,"a":2}},"d":{"type":"box","instructions":{"z":1,"a":2}}},"provider":{"z":1,"a":2},"trace":{"z":1,"a":2}}"#;
        let mut request: DecisionsRequest = serde_json::from_str(input).unwrap();
        sort_request_values(&mut request);
        let actual = serde_json::to_string(&request).unwrap();
        assert_eq!(
            actual,
            r#"{"model":"m","state":{"a":{"a":3,"z":2},"z":1},"questions":{"a":{"type":"noul","instructions":{"a":2,"z":1},"criteria":{"true":{"a":2,"z":1},"false":{"a":4,"z":3}}},"b":{"type":"choice","criteria":{"a":{"a":4,"z":3},"b":{"a":2,"z":1}},"instructions":{"a":2,"z":1}},"c":{"type":"score","criteria":[{"a":2,"z":1},{"a":4,"z":3}],"instructions":{"a":2,"z":1}},"d":{"type":"box","instructions":{"a":2,"z":1}}},"provider":{"a":2,"z":1},"trace":{"a":2,"z":1}}"#
        );
    }
}
