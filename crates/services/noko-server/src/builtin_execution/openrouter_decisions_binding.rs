//! Host-provisioned OpenRouter decisions authority.
use noko_ai_agents::{
    core::SecretString,
    driver::httpturn::StreamingHttpTransport,
    utilities::openrouter_decisions::{self as decisions, ClientConfig, DecisionsError, Question},
};
use noko_clock::Clock;
use noko_session::AdapterError;
use std::{collections::BTreeSet, time::Duration};
use tokio_util::sync::CancellationToken;

/// Decision policy and credential supplied by the composition root.
#[derive(Clone, Debug)]
pub struct OpenRouterDecisionsGrant {
    pub credential: SecretString,
    pub base_url: String,
    /// Allow loopback HTTP only for this host-provisioned client.
    pub allow_loopback_http: bool,
    pub allowed_models: BTreeSet<String>,
    pub question_kinds: BTreeSet<String>,
    pub extraction_models: BTreeSet<String>,
    pub max_items: usize,
    pub timeout: Duration,
}

fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized OpenRouter decisions request".into())
}
fn map_error(error: DecisionsError) -> AdapterError {
    match error {
        DecisionsError::Refused { .. } => AdapterError("refusal".into()),
        DecisionsError::InsufficientCredits => AdapterError("insufficient-credits".into()),
        _ => invalid(),
    }
}

// Validate the documented ProviderPreferences shape before forwarding it unchanged.
fn valid_provider_preferences(provider: Option<&serde_json::Value>) -> bool {
    let Some(provider) = provider else {
        return true;
    };
    let Some(fields) = provider.as_object() else {
        return false;
    };
    fields.iter().all(|(key, value)| match key.as_str() {
        "order" | "only" | "ignore" | "quantizations" => value
            .as_array()
            .is_some_and(|items| items.iter().all(serde_json::Value::is_string)),
        "allow_fallbacks" | "require_parameters" | "zdr" | "enforce_distillable_text" => {
            value.is_boolean()
        }
        "data_collection" => matches!(value.as_str(), Some("allow" | "deny")),
        "sort" => match value {
            serde_json::Value::String(s) => {
                matches!(s.as_str(), "price" | "throughput" | "latency")
            }
            serde_json::Value::Object(fields) => fields.iter().all(|(k, v)| match k.as_str() {
                "by" => matches!(v.as_str(), Some("price" | "throughput" | "latency")),
                "partition" => matches!(v.as_str(), Some("model" | "none")),
                _ => false,
            }),
            _ => false,
        },
        "preferred_min_throughput" | "preferred_max_latency" => {
            value.is_number()
                || value.as_object().is_some_and(|fields| {
                    fields.iter().all(|(k, v)| {
                        matches!(k.as_str(), "p50" | "p75" | "p90" | "p99") && v.is_number()
                    })
                })
        }
        "max_price" => value.as_object().is_some_and(|fields| {
            fields.iter().all(|(k, v)| {
                matches!(
                    k.as_str(),
                    "prompt" | "completion" | "image" | "audio" | "request"
                ) && (v.is_number() || v.is_string())
            })
        }),
        _ => false,
    })
}

impl OpenRouterDecisionsGrant {
    /// Evaluate a workflow request using host-controlled connection settings.
    pub async fn evaluate(
        &self,
        input: serde_json::Value,
        transport: &dyn StreamingHttpTransport,
        cancel: &CancellationToken,
    ) -> Result<serde_json::Value, AdapterError> {
        self.evaluate_with_host(input, transport, &noko_clock::SystemClock, cancel)
            .await
    }

    pub(super) async fn evaluate_with_host(
        &self,
        mut input: serde_json::Value,
        transport: &dyn StreamingHttpTransport,
        clock: &dyn Clock,
        cancel: &CancellationToken,
    ) -> Result<serde_json::Value, AdapterError> {
        if self.credential.expose_secret().trim().is_empty()
            || self.timeout.is_zero()
            || self.max_items == 0
        {
            return Err(invalid());
        }
        let object = input.as_object_mut().ok_or_else(invalid)?;
        let route = match object.remove("route") {
            None => "decisions".to_owned(),
            Some(serde_json::Value::String(route)) => route,
            _ => return Err(invalid()),
        };
        let mut config = ClientConfig::new(self.credential.clone());
        config.base_url = self.base_url.clone();
        config.timeout = self.timeout;
        config.allow_loopback_http = self.allow_loopback_http;
        match route.as_str() {
            "decisions" => {
                let req: decisions::DecisionsRequest =
                    serde_json::from_value(input).map_err(|_| invalid())?;
                if !valid_provider_preferences(req.provider.as_ref())
                    || !self.allowed_models.contains(&req.model)
                    || req.questions.is_empty()
                    || req.questions.len() > self.max_items
                    || req.questions.values().any(|question| {
                        !self.question_kinds.contains(match question {
                            Question::Noul { .. } => "Noul",
                            Question::Choice { .. } => "Choice",
                            Question::Score { .. } => "Score",
                            Question::Box { .. } => "Box",
                        })
                    })
                {
                    return Err(invalid());
                }
                let output = tokio::time::timeout(
                    self.timeout,
                    decisions::evaluate(req, &config, transport, clock, cancel),
                )
                .await
                .map_err(|_| invalid())?
                .map_err(map_error)?;
                serde_json::to_value(output).map_err(|_| invalid())
            }
            "extractions" => {
                let req: decisions::ExtractionRequest =
                    serde_json::from_value(input).map_err(|_| invalid())?;
                if !self.extraction_models.contains(&req.model)
                    || !(req.model.starts_with("perplexity/")
                        || req.model.starts_with("~perplexity/"))
                    || !self.allowed_models.contains(&req.model)
                    || req.fields.is_empty()
                    || req.fields.len() > self.max_items
                {
                    return Err(invalid());
                }
                let output = tokio::time::timeout(
                    self.timeout,
                    decisions::extract(req, &config, transport, clock, cancel),
                )
                .await
                .map_err(|_| invalid())?
                .map_err(map_error)?;
                serde_json::to_value(output).map_err(|_| invalid())
            }
            _ => Err(invalid()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::valid_provider_preferences;
    use serde_json::json;

    #[test]
    fn provider_preferences_validate_field_shapes() {
        assert!(valid_provider_preferences(Some(&json!({
            "order": ["provider"], "allow_fallbacks": false,
            "sort": {"by": "price", "partition": "model"},
            "preferred_min_throughput": {"p90": 10}
        }))));
        for invalid in [
            json!("provider"),
            json!({"order":"provider"}),
            json!({"allow_fallbacks":"false"}),
            json!({"unknown":true}),
            json!({"sort":"invalid"}),
            json!({"max_price":{"prompt":false}}),
        ] {
            assert!(!valid_provider_preferences(Some(&invalid)));
        }
    }
}
