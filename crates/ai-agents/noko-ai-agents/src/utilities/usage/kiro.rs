use chrono::{DateTime, NaiveDate, Utc};
use tokio_util::sync::CancellationToken;

use super::{
    CreditUnit, SubscriptionUsage, SubscriptionUsageProvider, UsageCommandSpec, UsageContext,
    UsageCredits, UsageErrorCode, UsageFetchError, UsageSource, UsageStatus, UsageWindow,
    UsageWindowKind,
};
use crate::{core::Vendor, env::resolve_vendor_executable, executor::BoxFuture};

pub struct KiroUsageProvider;

fn error(code: UsageErrorCode) -> UsageFetchError {
    UsageFetchError {
        code,
        message: "Kiro usage request failed".into(),
    }
}

impl SubscriptionUsageProvider for KiroUsageProvider {
    fn vendor(&self) -> Vendor {
        Vendor::KiroAcp
    }

    fn fetch<'a>(
        &'a self,
        ctx: &'a UsageContext,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<SubscriptionUsage, UsageFetchError>> {
        Box::pin(async move {
            let executable = resolve_vendor_executable(
                Vendor::KiroAcp,
                ctx.executable_override.as_deref(),
                &ctx.env,
            )
            .map_err(|_| error(UsageErrorCode::CliMissing))?;
            let spec = |v2| UsageCommandSpec {
                executable: executable.clone(),
                args: if v2 {
                    vec![
                        "chat".into(),
                        "--v2".into(),
                        "--no-interactive".into(),
                        "/usage".into(),
                    ]
                } else {
                    vec!["chat".into(), "--no-interactive".into(), "/usage".into()]
                },
                cwd: None,
                env: ctx.env.clone(),
                timeout: ctx.timeout,
                max_output_bytes: 65_536,
                watch_status_file: None,
            };
            let mut output = ctx.commands.run(spec(true), cancel.clone()).await?;
            let combined = format!(
                "{}\n{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            let lower = strip_ansi(&combined).to_ascii_lowercase();
            if !output.success
                && lower.contains("--v2")
                && [
                    "unexpected argument",
                    "unrecognized",
                    "unknown option",
                    "unknown argument",
                ]
                .iter()
                .any(|s| lower.contains(s))
            {
                output = ctx.commands.run(spec(false), cancel).await?;
            }
            let combined = format!(
                "{}\n{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            if !output.success {
                return Err(error(classify_kiro_error(&combined)));
            }
            parse_kiro_usage_text(&String::from_utf8_lossy(&output.stdout), ctx.clock.now())
                .map_err(|_| error(classify_kiro_error(&combined)))
        })
    }
}

pub fn strip_ansi(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut output = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            0x1b if i + 1 < bytes.len() => {
                let kind = bytes[i + 1];
                i += 2;
                if kind == b'[' {
                    while i < bytes.len() {
                        let byte = bytes[i];
                        i += 1;
                        if (0x40..=0x7e).contains(&byte) {
                            break;
                        }
                    }
                } else if kind == b']' {
                    while i < bytes.len() {
                        if bytes[i] == 7 {
                            i += 1;
                            break;
                        }
                        if bytes[i] == 0x1b && bytes.get(i + 1) == Some(&b'\\') {
                            i += 2;
                            break;
                        }
                        i += 1;
                    }
                }
            }
            b'\r' => {
                output.push(b'\n');
                i += 1;
                if bytes.get(i) == Some(&b'\n') {
                    i += 1;
                }
            }
            byte => {
                output.push(byte);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&output).into_owned()
}

fn number(value: &str) -> Result<f64, UsageFetchError> {
    let value = value
        .trim()
        .replace(',', "")
        .parse::<f64>()
        .map_err(|_| error(UsageErrorCode::InvalidResponse))?;
    if !value.is_finite() || value < 0.0 {
        return Err(error(UsageErrorCode::InvalidResponse));
    }
    Ok(value)
}

pub fn parse_kiro_usage_text(
    raw: &str,
    now: DateTime<Utc>,
) -> Result<SubscriptionUsage, UsageFetchError> {
    let text = strip_ansi(raw);
    let mut plan_tier = None;
    let mut reset = None;
    let mut primary = None;
    let mut fallback = None;
    for line in text.lines().map(str::trim) {
        let lower = line.to_ascii_lowercase();
        if lower.contains("estimated usage") {
            plan_tier = line
                .split('|')
                .nth(2)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned);
            if let Some(index) = lower.find("resets on ") {
                reset = line[index + "resets on ".len()..]
                    .trim_start()
                    .get(..10)
                    .and_then(|date| NaiveDate::parse_from_str(date, "%Y-%m-%d").ok())
                    .and_then(|date| date.and_hms_opt(0, 0, 0))
                    .map(|date| date.and_utc().to_rfc3339());
            }
        }
        if lower.starts_with("credits (") && lower.contains(" covered in plan)") {
            let end = lower
                .find(" covered in plan)")
                .ok_or_else(|| error(UsageErrorCode::InvalidResponse))?;
            let (used, limit) = line["credits (".len()..end]
                .split_once(" of ")
                .ok_or_else(|| error(UsageErrorCode::InvalidResponse))?;
            let rest = line[end + " covered in plan)".len()..].trim();
            let percent = if rest.is_empty() {
                None
            } else {
                let value = rest
                    .strip_prefix(',')
                    .and_then(|s| s.split_whitespace().next())
                    .and_then(|s| s.strip_suffix('%'))
                    .ok_or_else(|| error(UsageErrorCode::InvalidResponse))?;
                Some(number(value)?)
            };
            primary = Some((number(used)?, number(limit)?, percent));
        } else if (lower.starts_with("trial credits:") || lower.starts_with("bonus credits:"))
            && fallback.is_none()
            && let Some((used, limit)) = line
                .split_once(':')
                .and_then(|(_, value)| value.split_whitespace().next())
                .and_then(|s| s.split_once('/'))
        {
            fallback = Some((number(used)?, number(limit)?, None));
        }
    }
    let (used, limit, percent) = primary
        .or(fallback)
        .ok_or_else(|| error(UsageErrorCode::InvalidResponse))?;
    let utilization_pct = if limit == 0.0 {
        100.0
    } else {
        percent.unwrap_or(used / limit * 100.0)
    };
    let limit_hit = utilization_pct >= 100.0;
    Ok(SubscriptionUsage {
        vendor: Vendor::KiroAcp,
        plan_tier,
        status: if limit_hit {
            UsageStatus::LimitHit
        } else {
            UsageStatus::Available
        },
        limit_hit,
        next_reset_at: reset.clone(),
        windows: vec![UsageWindow {
            kind: UsageWindowKind::BillingCycle,
            minutes: 0,
            window_seconds: 0,
            utilization_pct,
            remaining_pct: (100.0 - utilization_pct).clamp(0.0, 100.0),
            used: Some(used),
            limit: Some(limit),
            resets_at: reset.clone(),
            limit_hit,
        }],
        credits: Some(UsageCredits {
            unit: CreditUnit::Credits,
            enabled: true,
            unlimited: false,
            used: Some(used),
            limit: Some(limit),
            balance: Some((limit - used).max(0.0)),
            used_percent: percent.or_else(|| (limit > 0.0).then_some(used / limit * 100.0)),
            resets_at: reset,
        }),
        source: UsageSource::CliText,
        captured_at: now,
        error_code: None,
    })
}

pub fn classify_kiro_error(output: &str) -> UsageErrorCode {
    let lower = output.to_ascii_lowercase();
    if [
        "not logged in",
        "kiro-cli login",
        "kiro_api_key",
        "no credentials",
    ]
    .iter()
    .any(|s| lower.contains(s))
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
    .any(|s| lower.contains(s))
    {
        UsageErrorCode::Unauthorized
    } else if ["rate limit", "too many requests", "429", "throttl"]
        .iter()
        .any(|s| lower.contains(s))
    {
        UsageErrorCode::RateLimited
    } else {
        UsageErrorCode::InvalidResponse
    }
}
