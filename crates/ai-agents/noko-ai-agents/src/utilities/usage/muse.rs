//! Muse subscription usage via its JSON command.
use chrono::{DateTime, Utc};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use super::{
    SubscriptionUsage, SubscriptionUsageProvider, UsageCommandSpec, UsageContext, UsageErrorCode,
    UsageFetchError, UsageSource, UsageStatus, UsageWindow, UsageWindowKind,
};
use crate::{core::Vendor, env::resolve_vendor_executable, executor::BoxFuture};

/// Retrieves subscription usage from the Muse CLI.
pub struct MuseUsageProvider;

impl SubscriptionUsageProvider for MuseUsageProvider {
    fn vendor(&self) -> Vendor {
        Vendor::MuseAcp
    }

    fn fetch<'a>(
        &'a self,
        ctx: &'a UsageContext,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<SubscriptionUsage, UsageFetchError>> {
        Box::pin(async move {
            let executable = resolve_vendor_executable(
                Vendor::MuseAcp,
                ctx.executable_override.as_deref(),
                &ctx.env,
            )
            .map_err(|_| error(UsageErrorCode::CliMissing))?;
            let output = ctx
                .commands
                .run(
                    UsageCommandSpec {
                        executable,
                        args: vec!["usage".into(), "--json".into()],
                        cwd: None,
                        env: ctx.env.clone(),
                        timeout: ctx.timeout,
                        max_output_bytes: 65_536,
                        watch_status_file: None,
                    },
                    cancel,
                )
                .await?;
            if !output.success {
                let text = format!(
                    "{}\n{}",
                    String::from_utf8_lossy(&output.stdout),
                    String::from_utf8_lossy(&output.stderr)
                );
                return Err(error(classify_muse_error(&text)));
            }
            let raw = std::str::from_utf8(&output.stdout)
                .map_err(|_| error(UsageErrorCode::InvalidResponse))?;
            parse_muse_usage_json(raw, ctx.clock.now())
        })
    }
}

fn error(code: UsageErrorCode) -> UsageFetchError {
    UsageFetchError {
        code,
        message: "Muse usage request failed".into(),
    }
}

/// Classifies CLI failure text without retaining it in the resulting error.
pub fn classify_muse_error(output: &str) -> UsageErrorCode {
    let text = output.to_ascii_lowercase();
    if [
        "not logged in",
        "muse login",
        "no credentials",
        "no_allowance",
        "api_key",
    ]
    .iter()
    .any(|s| text.contains(s))
    {
        UsageErrorCode::CredentialsMissing
    } else if [
        "unauthorized",
        "token expired",
        "session expired",
        "invalid token",
        "authentication failed",
        "401",
        "403",
    ]
    .iter()
    .any(|s| text.contains(s))
    {
        UsageErrorCode::Unauthorized
    } else if [
        "rate limit",
        "rate_limit",
        "too many requests",
        "429",
        "throttl",
    ]
    .iter()
    .any(|s| text.contains(s))
    {
        UsageErrorCode::RateLimited
    } else {
        UsageErrorCode::InvalidResponse
    }
}

fn timestamp(value: &Value) -> Option<DateTime<Utc>> {
    if let Some(raw) = value.as_i64() {
        if raw.unsigned_abs() >= 1_000_000_000_000 {
            DateTime::from_timestamp_millis(raw)
        } else {
            DateTime::from_timestamp(raw, 0)
        }
    } else if let Some(raw) = value
        .as_f64()
        .filter(|v| v.is_finite() && *v >= i64::MIN as f64 && *v <= i64::MAX as f64)
    {
        let raw = raw.round() as i64;
        if raw.unsigned_abs() >= 1_000_000_000_000 {
            DateTime::from_timestamp_millis(raw)
        } else {
            DateTime::from_timestamp(raw, 0)
        }
    } else {
        value
            .as_str()
            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
            .map(|t| t.with_timezone(&Utc))
    }
}

fn window(
    value: &Value,
    kind: UsageWindowKind,
    default_minutes: u64,
) -> Result<UsageWindow, UsageFetchError> {
    let obj = value
        .as_object()
        .ok_or_else(|| error(UsageErrorCode::InvalidResponse))?;
    let pct = obj
        .get("usedPercent")
        .or_else(|| obj.get("used_percent"))
        .and_then(Value::as_f64)
        .filter(|v| v.is_finite() && *v >= 0.0)
        .ok_or_else(|| error(UsageErrorCode::InvalidResponse))?;
    let minutes = obj
        .get("windowDurationMins")
        .or_else(|| obj.get("window_duration_mins"))
        .and_then(Value::as_u64)
        .filter(|v| *v > 0)
        .unwrap_or(default_minutes);
    let resets_at = ["resetsAtMs", "resets_at_ms", "resetsAt", "resets_at"]
        .iter()
        .find_map(|key| obj.get(*key))
        .and_then(timestamp)
        .map(|t| t.to_rfc3339());
    Ok(UsageWindow {
        kind,
        minutes,
        window_seconds: minutes.saturating_mul(60),
        utilization_pct: pct,
        remaining_pct: (100.0 - pct).clamp(0.0, 100.0),
        used: None,
        limit: None,
        resets_at,
        limit_hit: pct >= 100.0,
    })
}

/// Parses a Muse JSON usage response using the injected capture time as fallback.
pub fn parse_muse_usage_json(
    raw: &str,
    now: DateTime<Utc>,
) -> Result<SubscriptionUsage, UsageFetchError> {
    let value: Value =
        serde_json::from_str(raw).map_err(|_| error(UsageErrorCode::InvalidResponse))?;
    let obj = value
        .as_object()
        .ok_or_else(|| error(UsageErrorCode::InvalidResponse))?;
    let mut windows = Vec::new();
    let mut captured_at = now;
    let mut plan_tier = None;
    if let Some(allowance) = obj.get("allowance").and_then(Value::as_object) {
        plan_tier = ["tier", "planType", "plan_type"]
            .iter()
            .find_map(|key| allowance.get(*key).and_then(Value::as_str))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        captured_at = [
            "observedAtMs",
            "observed_at_ms",
            "observedAt",
            "observed_at",
        ]
        .iter()
        .find_map(|key| allowance.get(*key))
        .and_then(timestamp)
        .unwrap_or(now);
        if let Some(v) = allowance
            .get("window")
            .or_else(|| allowance.get("fiveHour"))
            .or_else(|| allowance.get("five_hour"))
        {
            windows.push(window(v, UsageWindowKind::FiveHour, 300)?);
        }
        if let Some(v) = allowance.get("weekly") {
            windows.push(window(v, UsageWindowKind::Weekly, 10_080)?);
        }
    } else {
        match obj
            .get("reason")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_ascii_lowercase()
            .as_str()
        {
            "server_sent_no_usage" => {
                let zero = serde_json::json!({"usedPercent": 0});
                windows.push(window(&zero, UsageWindowKind::FiveHour, 300)?);
                windows.push(window(&zero, UsageWindowKind::Weekly, 10_080)?);
            }
            "not_logged_in" | "api_key" | "no_allowance" => {
                return Err(error(UsageErrorCode::CredentialsMissing));
            }
            "unauthorized" | "token_expired" => return Err(error(UsageErrorCode::Unauthorized)),
            _ => return Err(error(classify_muse_error(raw))),
        }
    }
    if windows.is_empty() {
        return Err(error(UsageErrorCode::InvalidResponse));
    }
    let limit_hit = windows.iter().any(|w| w.limit_hit);
    let next_reset_at = super::earliest_reset_at(&windows);
    Ok(SubscriptionUsage {
        vendor: Vendor::MuseAcp,
        plan_tier,
        status: if limit_hit {
            UsageStatus::LimitHit
        } else {
            UsageStatus::Available
        },
        limit_hit,
        next_reset_at,
        windows,
        credits: None,
        source: UsageSource::CliJson,
        captured_at,
        error_code: None,
    })
}
