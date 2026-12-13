//! Antigravity status-line subscription usage.
use super::{
    SubscriptionUsage, SubscriptionUsageProvider, UsageCommandSpec, UsageContext, UsageErrorCode,
    UsageFetchError, UsageSource, UsageStatus, UsageWindow, UsageWindowKind,
};
use crate::{core::Vendor, env::resolve_vendor_executable, executor::BoxFuture};
use chrono::{DateTime, Utc};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

fn invalid() -> UsageFetchError {
    UsageFetchError {
        code: UsageErrorCode::InvalidResponse,
        message: "invalid Antigravity status".into(),
    }
}

pub struct GeminiUsageProvider {
    vendor: Vendor,
}
impl GeminiUsageProvider {
    pub fn new(vendor: Vendor) -> Self {
        Self { vendor }
    }
}
impl SubscriptionUsageProvider for GeminiUsageProvider {
    fn vendor(&self) -> Vendor {
        self.vendor
    }
    fn fetch<'a>(
        &'a self,
        ctx: &'a UsageContext,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<SubscriptionUsage, UsageFetchError>> {
        Box::pin(async move {
            let executable = resolve_vendor_executable(
                Vendor::Antigravity,
                ctx.executable_override.as_deref(),
                &ctx.env,
            )
            .map_err(|_| UsageFetchError {
                code: UsageErrorCode::CliMissing,
                message: "Antigravity executable unavailable".into(),
            })?;
            let mut env = ctx.env.clone();
            env.insert("TERM".into(), "xterm-256color".into());
            let output = ctx.commands.run(UsageCommandSpec { executable, args: vec!["--settings".into(), r#"{"statusLine":{"type":"command","command":"umask 077; /bin/cat > status.tmp && /bin/mv -f status.tmp status.json"}}"#.into()], cwd: None, env, timeout: ctx.timeout, max_output_bytes: 65_536, watch_status_file: Some("status.json".into()) }, cancel).await?;
            let bytes = output.status_file.as_deref().unwrap_or(&output.stdout);
            if !output.success || bytes.is_empty() {
                return Err(invalid());
            }
            let value: Value = serde_json::from_slice(bytes).map_err(|_| invalid())?;
            parse_gemini_status_json(self.vendor, &value, ctx.clock.now())
        })
    }
}

pub fn is_valid_antigravity_status(value: &Value) -> bool {
    value.get("product").and_then(Value::as_str) == Some("antigravity")
        && value
            .get("quota")
            .and_then(Value::as_object)
            .is_some_and(|quota| {
                let enabled: Vec<_> = ["gemini-5h", "gemini-weekly"]
                    .iter()
                    .filter_map(|key| quota.get(*key))
                    .filter(|window| window.get("disabled").and_then(Value::as_bool) != Some(true))
                    .collect();
                !enabled.is_empty()
                    && enabled.iter().all(|window| {
                        window
                            .get("remaining_fraction")
                            .and_then(Value::as_f64)
                            .is_some_and(|n| n.is_finite() && (0.0..=1.0).contains(&n))
                    })
            })
}

pub fn parse_gemini_status_json(
    vendor: Vendor,
    value: &Value,
    now: DateTime<Utc>,
) -> Result<SubscriptionUsage, UsageFetchError> {
    if !is_valid_antigravity_status(value) {
        return Err(invalid());
    }
    let quota = value
        .get("quota")
        .and_then(Value::as_object)
        .ok_or_else(invalid)?;
    let mut windows = Vec::new();
    for (key, kind, seconds) in [
        ("gemini-5h", UsageWindowKind::FiveHour, 18_000u64),
        ("gemini-weekly", UsageWindowKind::Weekly, 604_800u64),
    ] {
        let Some(window) = quota.get(key) else {
            continue;
        };
        if window.get("disabled").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let remaining = window
            .get("remaining_fraction")
            .and_then(Value::as_f64)
            .filter(|v| v.is_finite() && (0.0..=1.0).contains(v))
            .ok_or_else(invalid)?;
        let resets_at = window
            .get("reset_time")
            .and_then(Value::as_str)
            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
            .map(|t| t.with_timezone(&Utc))
            .or_else(|| {
                window
                    .get("reset_in_seconds")
                    .and_then(Value::as_i64)
                    .and_then(|s| now.checked_add_signed(chrono::Duration::try_seconds(s)?))
            })
            .map(|t| t.to_rfc3339());
        windows.push(UsageWindow {
            kind,
            minutes: seconds / 60,
            window_seconds: seconds,
            utilization_pct: (1.0 - remaining) * 100.0,
            remaining_pct: remaining * 100.0,
            used: None,
            limit: None,
            resets_at,
            limit_hit: remaining == 0.0,
        });
    }
    if windows.is_empty() {
        return Err(invalid());
    }
    let limit_hit = windows.iter().any(|w| w.limit_hit);
    let next_reset_at = super::earliest_reset_at(&windows);
    Ok(SubscriptionUsage {
        vendor,
        plan_tier: value
            .get("plan_tier")
            .and_then(Value::as_str)
            .map(str::to_owned),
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
        captured_at: now,
        error_code: None,
    })
}
