//! Codex app-server and optional WHAM subscription usage.
use super::{
    CodexUsageStrategy, CreditUnit, SubscriptionUsage, SubscriptionUsageProvider, UsageContext,
    UsageCredits, UsageErrorCode, UsageFetchError, UsageSource, UsageStatus, UsageWindow,
    UsageWindowKind,
};
use crate::{
    core::{AgentError, SecretString, Vendor},
    driver::{
        codex::appserver,
        httpturn::{Destination, HttpRequest},
    },
    env::resolve_vendor_executable,
    executor::BoxFuture,
};
use chrono::{DateTime, Utc};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

fn error(code: UsageErrorCode) -> UsageFetchError {
    UsageFetchError {
        code,
        message: "Codex usage request failed".into(),
    }
}
pub struct CodexUsageProvider;
impl SubscriptionUsageProvider for CodexUsageProvider {
    fn vendor(&self) -> Vendor {
        Vendor::Codex
    }
    fn fetch<'a>(
        &'a self,
        ctx: &'a UsageContext,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<SubscriptionUsage, UsageFetchError>> {
        Box::pin(async move {
            if ctx.codex_strategy == CodexUsageStrategy::AppServerStdio {
                let exe = resolve_vendor_executable(
                    Vendor::Codex,
                    ctx.executable_override.as_deref(),
                    &ctx.env,
                )
                .map_err(|_| error(UsageErrorCode::CliMissing))?;
                let value = appserver::read_rate_limits(&exe, &ctx.env, ctx.clock.clone(), cancel)
                    .await
                    .map_err(|e| {
                        error(if matches!(e, AgentError::Cancelled) {
                            UsageErrorCode::Cancelled
                        } else {
                            UsageErrorCode::InvalidResponse
                        })
                    })?;
                return super::normalize(Vendor::Codex, &value, ctx.clock.now())
                    .map_err(|_| error(UsageErrorCode::InvalidResponse));
            }
            let home = ctx
                .env
                .get("CODEX_HOME")
                .map(std::path::PathBuf::from)
                .or_else(|| {
                    ctx.env
                        .get("HOME")
                        .map(|v| std::path::PathBuf::from(v).join(".codex"))
                })
                .ok_or_else(|| error(UsageErrorCode::CredentialsMissing))?;
            match fetch_api(ctx, &home, &cancel).await {
                Ok(result) => Ok(result),
                Err(e) if e.code == UsageErrorCode::Cancelled || cancel.is_cancelled() => {
                    Err(error(UsageErrorCode::Cancelled))
                }
                Err(e) => fallback(ctx, &home).ok_or(e),
            }
        })
    }
}
async fn fetch_api(
    ctx: &UsageContext,
    home: &std::path::Path,
    cancel: &CancellationToken,
) -> Result<SubscriptionUsage, UsageFetchError> {
    let raw = ctx.files.read_bounded(&home.join("auth.json"), 1_048_576)?;
    let payload = SecretString::new(
        String::from_utf8(raw).map_err(|_| error(UsageErrorCode::CredentialsUnreadable))?,
    );
    let auth: Value = serde_json::from_str(payload.expose_secret())
        .map_err(|_| error(UsageErrorCode::CredentialsUnreadable))?;
    let token = SecretString::new(
        auth["tokens"]["access_token"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| error(UsageErrorCode::CredentialsMissing))?,
    );
    let account = SecretString::new(
        auth["tokens"]["account_id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| error(UsageErrorCode::CredentialsMissing))?,
    );
    let authorization = SecretString::new(format!("Bearer {}", token.expose_secret()));
    let mut headers = http::HeaderMap::new();
    let mut authorization_header = http::HeaderValue::from_str(authorization.expose_secret())
        .map_err(|_| error(UsageErrorCode::CredentialsUnreadable))?;
    authorization_header.set_sensitive(true);
    headers.insert(http::header::AUTHORIZATION, authorization_header);
    let mut account_header = http::HeaderValue::from_str(account.expose_secret())
        .map_err(|_| error(UsageErrorCode::CredentialsUnreadable))?;
    account_header.set_sensitive(true);
    headers.insert("chatgpt-account-id", account_header);
    let req = HttpRequest {
        method: http::Method::GET,
        url: "https://chatgpt.com/backend-api/wham/usage".into(),
        headers,
        body: bytes::Bytes::new(),
        timeout: Some(ctx.timeout),
    };
    let response = ctx
        .http
        .send_buffered_to(req, Destination::Public, 1_048_576, cancel)
        .await
        .map_err(|_| {
            error(if cancel.is_cancelled() {
                UsageErrorCode::Cancelled
            } else {
                UsageErrorCode::NetworkError
            })
        })?;
    if response.status != 200 {
        return Err(error(match response.status {
            401 | 403 => UsageErrorCode::Unauthorized,
            429 => UsageErrorCode::RateLimited,
            _ => UsageErrorCode::HttpError,
        }));
    }
    let value: Value = serde_json::from_slice(&response.body)
        .map_err(|_| error(UsageErrorCode::InvalidResponse))?;
    parse(&value, ctx.clock.now(), false)
}
fn fallback(ctx: &UsageContext, home: &std::path::Path) -> Option<SubscriptionUsage> {
    let now = ctx.clock.now();
    for path in ctx
        .files
        .list_jsonl_by_mtime_desc(&home.join("sessions"), 10)
        .ok()?
    {
        let Ok(bytes) = ctx.files.read_tail_bounded(&path, 1_048_576) else {
            continue;
        };
        for line in bytes.split(|b| *b == b'\n').rev() {
            let Ok(value) = serde_json::from_slice::<Value>(line) else {
                continue;
            };
            if value["type"] != "event_msg" || value["payload"]["type"] != "token_count" {
                continue;
            }
            let limits = &value["payload"]["rate_limits"];
            if !limits.is_object() {
                continue;
            }
            let Some(observed) = value["timestamp"]
                .as_str()
                .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                .map(|v| v.with_timezone(&Utc))
            else {
                continue;
            };
            if let Ok(mut result) = parse(limits, observed, true) {
                result.windows.retain(|w| {
                    w.resets_at
                        .as_ref()
                        .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                        .is_none_or(|t| t.with_timezone(&Utc) > now)
                });
                if !result.windows.is_empty() {
                    result.limit_hit = result.windows.iter().any(|w| w.limit_hit);
                    result.next_reset_at = super::earliest_reset_at(&result.windows);
                    result.captured_at = now;
                    return Some(result);
                }
            }
        }
    }
    None
}

fn parse(
    value: &Value,
    now: DateTime<Utc>,
    stale: bool,
) -> Result<SubscriptionUsage, UsageFetchError> {
    if !value.is_object() {
        return Err(error(UsageErrorCode::InvalidResponse));
    }
    let limits = if stale { value } else { &value["rate_limit"] };
    let keys = if stale {
        ["primary", "secondary"]
    } else {
        ["primary_window", "secondary_window"]
    };
    let mut windows = Vec::new();
    for key in keys {
        let w = &limits[key];
        if w.is_null() {
            continue;
        }
        let Some(pct) = w["used_percent"]
            .as_f64()
            .filter(|v| v.is_finite() && *v >= 0.0)
        else {
            continue;
        };
        let seconds = if stale {
            w["window_minutes"].as_u64().and_then(|v| v.checked_mul(60))
        } else {
            w["limit_window_seconds"].as_u64()
        };
        let Some(seconds) = seconds.filter(|v| *v > 0) else {
            continue;
        };
        let absolute = if stale { "resets_at" } else { "reset_at" };
        let relative = if stale {
            "resets_in_seconds"
        } else {
            "reset_after_seconds"
        };
        let reset = w[absolute]
            .as_i64()
            .and_then(|v| DateTime::from_timestamp(v, 0))
            .or_else(|| {
                w[relative]
                    .as_i64()
                    .and_then(|v| now.checked_add_signed(chrono::Duration::try_seconds(v)?))
            })
            .map(|t| t.to_rfc3339());
        let minutes = seconds / 60;
        windows.push(UsageWindow {
            kind: match seconds {
                18_000 => UsageWindowKind::FiveHour,
                604_800 => UsageWindowKind::Weekly,
                _ => UsageWindowKind::Other(minutes),
            },
            minutes,
            window_seconds: seconds,
            utilization_pct: pct,
            remaining_pct: (100.0 - pct).clamp(0.0, 100.0),
            used: None,
            limit: None,
            resets_at: reset,
            limit_hit: pct >= 100.0,
        });
    }
    let c = &value["credits"];
    let enabled = c["has_credits"].as_bool();
    let unlimited = c["unlimited"].as_bool();
    let credits = (enabled.is_some() || unlimited.is_some()).then(|| UsageCredits {
        unit: CreditUnit::Credits,
        enabled: enabled.unwrap_or(unlimited.unwrap_or(false)),
        unlimited: unlimited.unwrap_or(false),
        used: None,
        limit: None,
        balance: c["balance"]
            .as_f64()
            .or_else(|| c["balance"].as_str().and_then(|s| s.parse().ok())),
        used_percent: None,
        resets_at: None,
    });
    if windows.is_empty() && credits.is_none() {
        return Err(error(UsageErrorCode::InvalidResponse));
    }
    let hit = windows.iter().any(|w| w.limit_hit);
    let next_reset_at = super::earliest_reset_at(&windows);
    Ok(SubscriptionUsage {
        vendor: Vendor::Codex,
        plan_tier: value["plan_type"].as_str().map(str::to_owned),
        status: if stale {
            UsageStatus::Stale
        } else if hit {
            UsageStatus::LimitHit
        } else {
            UsageStatus::Available
        },
        limit_hit: hit,
        next_reset_at,
        windows,
        credits,
        source: if stale {
            UsageSource::SessionFallback
        } else {
            UsageSource::OAuthApi
        },
        captured_at: now,
        error_code: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;
    use serde_json::json;

    #[test]
    fn parses_wham_windows_and_credits() {
        let now = Utc.timestamp_opt(1_700_000_000, 0).single().unwrap();
        let usage = parse(&json!({"plan_type":"plus", "rate_limit":{"primary_window":{"used_percent":25.0,"limit_window_seconds":18000,"reset_after_seconds":60}},"credits":{"has_credits":true,"balance":"12.5"}}), now, false).unwrap();
        assert_eq!(usage.plan_tier.as_deref(), Some("plus"));
        assert_eq!(usage.windows[0].remaining_pct, 75.0);
        assert_eq!(
            usage.windows[0].resets_at.as_deref(),
            Some("2023-11-14T22:14:20+00:00")
        );
        assert_eq!(usage.credits.unwrap().balance, Some(12.5));
    }

    #[test]
    fn parses_session_relative_reset_from_observation() {
        let observed = Utc.timestamp_opt(1_700_000_000, 0).single().unwrap();
        let usage = parse(
            &json!({"primary":{"used_percent":100.0,"window_minutes":300,"resets_in_seconds":60}}),
            observed,
            true,
        )
        .unwrap();
        assert_eq!(usage.status, UsageStatus::Stale);
        assert!(usage.limit_hit);
        assert_eq!(
            usage.windows[0].resets_at.as_deref(),
            Some("2023-11-14T22:14:20+00:00")
        );
    }
}
