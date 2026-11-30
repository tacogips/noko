use crate::{
    core::{AgentError, EnvMap, Vendor},
    driver::httpturn::{HttpRequest, StreamingHttpTransport},
};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method};
use noko_clock::Clock;
use serde_json::Value;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PricingMode {
    Auto,
    Offline,
    Off,
}
#[derive(Debug, Clone, PartialEq)]
pub struct ModelPricing {
    pub input_per_million_usd: f64,
    pub output_per_million_usd: f64,
    pub source: String,
}
#[derive(Debug, Clone, PartialEq)]
pub struct ModelInfo {
    pub id: String,
    pub display_name: Option<String>,
    pub context_window: Option<u64>,
    pub pricing: Option<ModelPricing>,
}
#[derive(Debug, Clone)]
pub struct ListModelsRequest {
    pub vendor: Vendor,
    pub protocol_version: String,
    pub base_url: Option<String>,
    pub api_key_env: Option<String>,
    pub pricing_mode: PricingMode,
    pub env: EnvMap,
}

pub async fn list_models(
    req: ListModelsRequest,
    transport: &dyn StreamingHttpTransport,
    _clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<Vec<ModelInfo>, AgentError> {
    if req.protocol_version != "1.0" {
        return Err(AgentError::UnsupportedProtocolVersion(req.protocol_version));
    }
    if req.vendor.is_cli() {
        return Err(AgentError::UnsupportedCapability {
            code: -32020,
            message: "model listing unsupported".into(),
        });
    }
    let base = req.base_url.as_deref().unwrap_or(match req.vendor {
        Vendor::OpenAi => "https://api.openai.com/v1",
        Vendor::Anthropic => "https://api.anthropic.com/v1",
        Vendor::Gemini => "https://generativelanguage.googleapis.com/v1beta",
        Vendor::OpenRouter => "https://openrouter.ai/api/v1",
        _ => "https://api.cursor.com/v0",
    });
    let mut headers = HeaderMap::new();
    if req.vendor == Vendor::Anthropic {
        headers.insert("anthropic-version", HeaderValue::from_static("2023-06-01"));
    }
    if let Some(key) = req
        .api_key_env
        .as_deref()
        .or_else(|| req.vendor.default_api_key_env())
        .and_then(|name| req.env.get(name))
        .filter(|key| !key.trim().is_empty())
    {
        let (name, value) = match req.vendor {
            Vendor::Anthropic => ("x-api-key", key.to_owned()),
            Vendor::Gemini => ("x-goog-api-key", key.to_owned()),
            Vendor::CursorApi => (
                "authorization",
                format!("Basic {}", STANDARD.encode(format!("{key}:"))),
            ),
            _ => ("authorization", format!("Bearer {key}")),
        };
        headers.insert(
            name,
            HeaderValue::from_str(&value)
                .map_err(|_| AgentError::InvalidParams("invalid credential".into()))?,
        );
    }
    let request = HttpRequest {
        method: Method::GET,
        url: format!("{}/models", base.trim_end_matches('/')),
        headers,
        body: Bytes::new(),
        timeout: Some(Duration::from_secs(15)),
    };
    let response = transport
        .send_buffered(request, 67_108_864, cancel)
        .await
        .map_err(|_| AgentError::Transport {
            code: -32010,
            message: "model listing transport failed".into(),
            unknown_outcome: false,
        })?;
    if !(200..300).contains(&response.status) {
        return Err(AgentError::Protocol {
            code: -32010,
            message: format!("model listing HTTP status {}", response.status),
        });
    }
    let body: Value = serde_json::from_slice(&response.body).map_err(|_| AgentError::Protocol {
        code: -32010,
        message: "invalid model listing".into(),
    })?;
    let entries = body
        .get("data")
        .or_else(|| body.get("models"))
        .and_then(Value::as_array)
        .ok_or_else(|| AgentError::Protocol {
            code: -32010,
            message: "invalid model listing".into(),
        })?;
    let mut models: Vec<_> = entries
        .iter()
        .filter_map(|value| model_info(value, req.vendor))
        .collect();
    if req.pricing_mode != PricingMode::Off {
        let mut tables = Vec::new();
        if let Some((current, legacy)) = crate::env::resolve_pricing_cache_dirs(&req.env) {
            for dir in [current, legacy] {
                if let Ok(bytes) = std::fs::read(dir.join("model-prices.json"))
                    && let Ok(table) = serde_json::from_slice::<Value>(&bytes)
                {
                    tables.push((table, "cache"));
                }
            }
        }
        if req.pricing_mode == PricingMode::Auto
            && models.iter().any(|model| {
                !tables.iter().any(|(table, _)| {
                    req.vendor
                        .pricing_lookup_keys(&model.id)
                        .iter()
                        .any(|key| table.get(key).and_then(price_fields).is_some())
                })
            })
        {
            let remote = HttpRequest { method: Method::GET, url: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json".into(), headers: HeaderMap::new(), body: Bytes::new(), timeout: Some(Duration::from_secs(15)) };
            if let Ok(response) = transport.send_buffered(remote, 67_108_864, cancel).await
                && (200..300).contains(&response.status)
                && let Ok(table) = serde_json::from_slice::<Value>(&response.body)
            {
                if let Some((current, _)) = crate::env::resolve_pricing_cache_dirs(&req.env) {
                    cache_table(&current, &response.body);
                }
                tables.push((table, "litellm"));
            }
        }
        if let Ok(table) = serde_json::from_str::<Value>(
            r#"{"claude-3-5-sonnet-20241022":{"input_cost_per_token":0.000003,"output_cost_per_token":0.000015}}"#,
        ) {
            tables.push((table, "fallback"));
        }
        if let Ok(table) =
            serde_json::from_str::<Value>(include_str!("../../../assets/model-prices.json"))
        {
            tables.push((table, "embedded"));
        }
        for model in &mut models {
            for (table, source) in &tables {
                for key in req.vendor.pricing_lookup_keys(&model.id) {
                    if let Some(p) = table.get(&key)
                        && let Some((input, output)) = price_fields(p)
                    {
                        model.pricing = Some(ModelPricing {
                            input_per_million_usd: input * 1_000_000.0,
                            output_per_million_usd: output * 1_000_000.0,
                            source: (*source).into(),
                        });
                        break;
                    }
                }
                if model.pricing.is_some() {
                    break;
                }
            }
        }
    }
    Ok(models)
}

fn model_info(value: &Value, vendor: Vendor) -> Option<ModelInfo> {
    if vendor == Vendor::CursorApi
        && let Some(id) = value.as_str()
    {
        return (!id.trim().is_empty()).then(|| ModelInfo {
            id: id.to_owned(),
            display_name: None,
            context_window: None,
            pricing: None,
        });
    }

    let (id, display_name, context_window) = if vendor == Vendor::OpenRouter {
        (
            value
                .get("id")
                .and_then(Value::as_str)
                .filter(|id| !id.trim().is_empty())?,
            value.get("name").and_then(Value::as_str),
            value.get("context_length").and_then(Value::as_u64),
        )
    } else {
        (
            value.get("id").or_else(|| value.get("name"))?.as_str()?,
            None,
            if vendor == Vendor::Anthropic {
                value.get("max_input_tokens").and_then(Value::as_u64)
            } else {
                None
            },
        )
    };
    Some(ModelInfo {
        id: id.to_owned(),
        display_name: display_name
            .or_else(|| {
                value
                    .get("display_name")
                    .or_else(|| value.get("displayName"))
                    .and_then(Value::as_str)
            })
            .map(str::to_owned),
        context_window: context_window.or_else(|| {
            value
                .get("context_window")
                .or_else(|| value.get("inputTokenLimit"))
                .and_then(Value::as_u64)
        }),
        pricing: None,
    })
}

fn price_fields(value: &Value) -> Option<(f64, f64)> {
    let input = value.get("input_cost_per_token")?.as_f64()?;
    let output = value.get("output_cost_per_token")?.as_f64()?;
    if input.is_finite() && output.is_finite() && input >= 0.0 && output >= 0.0 {
        Some((input, output))
    } else {
        None
    }
}

fn cache_table(dir: &std::path::Path, body: &[u8]) {
    use std::io::Write;
    if std::fs::create_dir_all(dir).is_err() {
        return;
    }
    let temp = dir.join(format!(".model-prices-{}.tmp", uuid::Uuid::new_v4()));
    if let Ok(mut file) = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&temp)
    {
        if file.write_all(body).is_ok() {
            let _ = std::fs::rename(&temp, dir.join("model-prices.json"));
        }
        let _ = std::fs::remove_file(temp);
    }
}
