use crate::{
    core::{AgentError, EnvMap, RetryPolicy},
    driver::httpturn::{
        HttpRequest, StreamingHttpTransport, TransportFailure, execute_buffered_with_retry,
    },
};
use bytes::Bytes;
use http::{
    HeaderMap, HeaderValue, Method,
    header::{AUTHORIZATION, CONTENT_TYPE},
};
use noko_clock::Clock;
use serde_json::{Value, json};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone)]
pub enum DecisionKind {
    Choice { options: Vec<String> },
    Score { min: f64, max: f64 },
    Noul,
}
#[derive(Debug, Clone)]
pub struct DecisionRequest {
    pub protocol_version: String,
    pub model: String,
    pub prompt: String,
    pub kind: DecisionKind,
    pub base_url: Option<String>,
    pub api_key_env: Option<String>,
    pub safe_method: bool,
    pub retry: RetryPolicy,
    pub env: EnvMap,
}
#[derive(Debug, Clone)]
pub struct DecisionResult {
    pub value: Value,
    pub raw: Value,
}

pub async fn decide(
    req: DecisionRequest,
    transport: &dyn StreamingHttpTransport,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<DecisionResult, AgentError> {
    if req.protocol_version != "1.0" {
        return Err(AgentError::InvalidParams(
            "unsupported protocol version".into(),
        ));
    }
    let kind = match &req.kind {
        DecisionKind::Choice { options }
            if !options.is_empty()
                && options.iter().all(|x| !x.trim().is_empty())
                && options
                    .iter()
                    .collect::<std::collections::HashSet<_>>()
                    .len()
                    == options.len() =>
        {
            json!({"type":"choice", "options":options})
        }
        DecisionKind::Score { min, max } if min.is_finite() && max.is_finite() && min < max => {
            json!({"type":"score", "min":min, "max":max})
        }
        DecisionKind::Noul => json!({"type":"noul"}),
        _ => return Err(AgentError::InvalidParams("invalid decision kind".into())),
    };
    if req.prompt.trim().is_empty() || req.model.trim().is_empty() {
        return Err(AgentError::InvalidParams(
            "model and prompt are required".into(),
        ));
    }
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    if let Some(key) = req
        .env
        .get(req.api_key_env.as_deref().unwrap_or("OPENROUTER_API_KEY"))
    {
        let header = HeaderValue::from_str(&format!("Bearer {key}"))
            .map_err(|_| AgentError::InvalidParams("invalid credential".into()))?;
        headers.insert(AUTHORIZATION, header);
    }
    let body = json!({"model": req.model, "prompt": req.prompt, "kind": kind});
    let http = HttpRequest {
        method: Method::POST,
        url: format!(
            "{}/decisions",
            req.base_url
                .as_deref()
                .unwrap_or("https://openrouter.ai/api/v1")
                .trim_end_matches('/')
        ),
        headers,
        body: Bytes::from(body.to_string()),
        timeout: Some(Duration::from_secs(60)),
    };
    let gated = DecisionTransport(transport);
    let response = execute_buffered_with_retry(
        &gated,
        http,
        67_108_864,
        req.safe_method,
        req.retry,
        clock,
        cancel,
    )
    .await
    .map_err(|error| {
        let unknown = matches!(
            error,
            TransportFailure::Transport {
                bytes_written: true,
                ..
            }
        );
        AgentError::Transport {
            code: if unknown { -32030 } else { -32010 },
            message: "decision transport failed".into(),
            unknown_outcome: unknown,
        }
    })?;
    if !(200..300).contains(&response.status) {
        return Err(AgentError::Transport {
            code: -32010,
            message: format!("decision HTTP status {}", response.status),
            unknown_outcome: false,
        });
    }
    let raw: Value = serde_json::from_slice(&response.body).map_err(|_| invalid_response())?;
    let value = raw.get("value").cloned().ok_or_else(invalid_response)?;
    let valid = match &req.kind {
        DecisionKind::Choice { options } => value
            .as_str()
            .is_some_and(|s| options.iter().any(|x| x == s)),
        DecisionKind::Score { min, max } => value
            .as_f64()
            .is_some_and(|v| v.is_finite() && v >= *min && v <= *max),
        DecisionKind::Noul => value
            .as_f64()
            .is_some_and(|v| v.is_finite() && (0.0..=1.0).contains(&v)),
    };
    if !valid {
        return Err(invalid_response());
    }
    Ok(DecisionResult { value, raw })
}
fn invalid_response() -> AgentError {
    AgentError::Protocol {
        code: -32031,
        message: "invalid decision response".into(),
    }
}

// Shared transport retries can classify an unwritten Sending stage as retryable.
// Decision POSTs only admit a positively identified BeforeSend failure.
struct DecisionTransport<'a>(&'a dyn StreamingHttpTransport);
impl StreamingHttpTransport for DecisionTransport<'_> {
    fn send_buffered<'a>(
        &'a self,
        req: HttpRequest,
        limit: u64,
        cancel: &'a CancellationToken,
    ) -> crate::executor::BoxFuture<
        'a,
        Result<crate::driver::httpturn::BufferedHttpResponse, TransportFailure>,
    > {
        Box::pin(async move {
            match self.0.send_buffered(req, limit, cancel).await {
                Err(TransportFailure::Transport {
                    stage: crate::driver::httpturn::DispatchStage::Sending,
                    bytes_written: false,
                    message,
                }) => Err(TransportFailure::Transport {
                    stage: crate::driver::httpturn::DispatchStage::Response,
                    bytes_written: false,
                    message,
                }),
                result => result,
            }
        })
    }
    fn send_streaming<'a>(
        &'a self,
        req: HttpRequest,
        cancel: &'a CancellationToken,
    ) -> crate::executor::BoxFuture<
        'a,
        Result<crate::driver::httpturn::StreamingHttpResponse, TransportFailure>,
    > {
        self.0.send_streaming(req, cancel)
    }
}
