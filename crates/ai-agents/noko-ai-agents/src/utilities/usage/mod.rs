//! Subscription usage obtained through the vendor's standard-input protocol.
use std::sync::Arc;

use noko_clock::Clock;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    core::{AgentError, ChildEnvironment, EnvMap, Vendor},
    driver::{
        codex::appserver,
        lineexchange::LineExchange,
        proc::{DEFAULT_KILL_GRACE, MAX_STREAM_LINE_BYTES, ProcessError, ProcessRequest},
    },
    env::resolve_vendor_executable,
};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UsageWindowKind {
    FiveHour,
    Weekly,
    Other(u64),
}

#[derive(Debug, Clone, PartialEq)]
pub struct UsageWindow {
    pub kind: UsageWindowKind,
    pub minutes: u64,
    pub utilization_pct: f64,
    pub resets_at: Option<String>,
    pub limit_hit: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SubscriptionUsage {
    pub vendor: Vendor,
    pub status: String,
    pub limit_hit: bool,
    pub next_reset_at: Option<String>,
    pub windows: Vec<UsageWindow>,
}

/// Query a supported CLI vendor without reading credentials or using HTTP.
pub async fn subscription_usage(
    vendor: Vendor,
    protocol_version: &str,
    executable: Option<&str>,
    env: &EnvMap,
    clock: Arc<dyn Clock>,
    cancel: CancellationToken,
) -> Result<SubscriptionUsage, AgentError> {
    if protocol_version != "1.0" {
        return Err(AgentError::UnsupportedProtocolVersion(
            protocol_version.into(),
        ));
    }
    if !vendor.supports_usage() {
        return Err(AgentError::UnsupportedCapability {
            code: -32040,
            message: "subscription usage unsupported".into(),
        });
    }
    let executable = resolve_vendor_executable(vendor, executable, env)?;
    let value = match vendor {
        Vendor::ClaudeCode => claude_usage(executable, env, clock, &cancel).await?,
        Vendor::Codex => appserver::read_rate_limits(&executable, env, clock, cancel).await?,
        _ => unreachable!("usage capability is restricted to CLI vendors"),
    };
    normalize(vendor, &value)
}

fn process_error(error: ProcessError) -> AgentError {
    match error {
        ProcessError::Cancelled => AgentError::Cancelled,
        error => AgentError::Process(error.to_string()),
    }
}

async fn claude_usage(
    executable: String,
    env: &EnvMap,
    clock: Arc<dyn Clock>,
    cancel: &CancellationToken,
) -> Result<Value, AgentError> {
    let request = ProcessRequest {
        executable,
        args: vec![
            "--input-format".into(),
            "stream-json".into(),
            "--output-format".into(),
            "stream-json".into(),
            "--verbose".into(),
            "--print".into(),
        ],
        cwd: None,
        env: env.clone(),
        extra_env: ChildEnvironment::new(),
        stdin: None,
        kill_grace: DEFAULT_KILL_GRACE,
        max_stdout_line_bytes: MAX_STREAM_LINE_BYTES,
        max_stderr_line_bytes: MAX_STREAM_LINE_BYTES,
    };
    let mut exchange = LineExchange::spawn(request, clock, noko_redact::Redactor::new())
        .await
        .map_err(process_error)?;
    let mut query =
        json!({"type":"control_request", "request_id":"usage", "request":{"subtype":"get_usage"}});
    query.sort_all_objects();
    let result = async {
        exchange
            .write_line(query.to_string().as_bytes(), cancel)
            .await
            .map_err(process_error)?;
        while let Some(line) = exchange.read_line(cancel).await.map_err(process_error)? {
            let Ok(value) = serde_json::from_slice::<Value>(&line) else {
                continue;
            };
            if value.get("type").and_then(Value::as_str) == Some("control_response") {
                return Ok(value);
            }
        }
        Err(AgentError::Protocol {
            code: -32010,
            message: "usage response missing".into(),
        })
    }
    .await;
    let close = exchange.close().await.map_err(process_error);
    match result {
        Err(error) => Err(error),
        Ok(value) => {
            close?;
            Ok(value)
        }
    }
}

fn normalize(vendor: Vendor, value: &Value) -> Result<SubscriptionUsage, AgentError> {
    let mut windows = Vec::new();
    collect_windows(value, None, &mut windows);
    if windows.is_empty() {
        return Err(AgentError::Protocol {
            code: -32010,
            message: "invalid usage response".into(),
        });
    }
    let limit_hit = windows.iter().any(|window| window.limit_hit);
    let next_reset_at = windows
        .iter()
        .filter_map(|window| window.resets_at.as_ref())
        .min_by(|a, b| reset_order(a).cmp(&reset_order(b)).then_with(|| a.cmp(b)))
        .cloned();
    Ok(SubscriptionUsage {
        vendor,
        status: if limit_hit { "limit_hit" } else { "available" }.into(),
        limit_hit,
        next_reset_at,
        windows,
    })
}

fn reset_order(value: &str) -> (u8, i64, u32) {
    if let Ok(seconds) = value.parse::<i64>() {
        return (0, seconds, 0);
    }
    if let Ok(timestamp) = chrono::DateTime::parse_from_rfc3339(value) {
        return (0, timestamp.timestamp(), timestamp.timestamp_subsec_nanos());
    }
    (1, 0, 0)
}

fn collect_windows(value: &Value, inferred_minutes: Option<u64>, windows: &mut Vec<UsageWindow>) {
    match value {
        Value::Array(values) => {
            for value in values {
                collect_windows(value, None, windows);
            }
        }
        Value::Object(map) => {
            let minutes = [
                "minutes",
                "windowDurationMins",
                "window_duration_mins",
                "windowMinutes",
            ]
            .iter()
            .find_map(|key| map.get(*key).and_then(Value::as_u64))
            .or(inferred_minutes);
            let utilization = [
                "utilization_pct",
                "utilizationPct",
                "utilization",
                "usedPercent",
                "used_percent",
            ]
            .iter()
            .find_map(|key| map.get(*key).and_then(Value::as_f64));
            if let (Some(minutes), Some(utilization_pct)) = (minutes, utilization) {
                let resets_at = ["resets_at", "resetsAt", "resetAt"]
                    .iter()
                    .find_map(|key| map.get(*key))
                    .and_then(|v| {
                        v.as_str()
                            .map(str::to_owned)
                            .or_else(|| v.as_i64().map(|n| n.to_string()))
                    });
                let limit_hit = map
                    .get("limitHit")
                    .or_else(|| map.get("limit_hit"))
                    .and_then(Value::as_bool)
                    .unwrap_or(utilization_pct >= 100.0);
                windows.push(UsageWindow {
                    kind: match minutes {
                        300 => UsageWindowKind::FiveHour,
                        10080 => UsageWindowKind::Weekly,
                        other => UsageWindowKind::Other(other),
                    },
                    minutes,
                    utilization_pct,
                    resets_at,
                    limit_hit,
                });
            } else {
                for (key, value) in map {
                    let inferred = match key.as_str() {
                        "five_hour" | "fiveHour" => Some(300),
                        "seven_day" | "weekly" => Some(10080),
                        _ => None,
                    };
                    collect_windows(value, inferred, windows);
                }
            }
        }
        _ => {}
    }
}
