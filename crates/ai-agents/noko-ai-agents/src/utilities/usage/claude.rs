//! Claude subscription usage using the stdio or OAuth strategy.
use std::path::PathBuf;

use http::{HeaderMap, HeaderValue, Method, header::AUTHORIZATION};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use super::{
    ClaudeUsageStrategy, CreditUnit, SubscriptionUsage, SubscriptionUsageProvider, UsageContext,
    UsageCredits, UsageErrorCode, UsageFetchError, UsageSource, UsageStatus, UsageWindow,
    UsageWindowKind,
};
use crate::{
    core::{AgentError, SecretString, Vendor},
    driver::httpturn::{Destination, HttpRequest, TransportFailure},
    env::resolve_vendor_executable,
    executor::BoxFuture,
};

/// Fetches Claude subscription usage with the strategy selected by the host.
pub struct ClaudeUsageProvider;

fn failure(code: UsageErrorCode) -> UsageFetchError {
    UsageFetchError {
        code,
        message: "Claude usage request failed".into(),
    }
}

impl SubscriptionUsageProvider for ClaudeUsageProvider {
    fn vendor(&self) -> Vendor {
        Vendor::ClaudeCode
    }

    fn fetch<'a>(
        &'a self,
        ctx: &'a UsageContext,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<SubscriptionUsage, UsageFetchError>> {
        Box::pin(async move {
            match ctx.claude_strategy {
                ClaudeUsageStrategy::CliStdio => {
                    let executable = resolve_vendor_executable(
                        Vendor::ClaudeCode,
                        ctx.executable_override.as_deref(),
                        &ctx.env,
                    )
                    .map_err(|_| failure(UsageErrorCode::CliMissing))?;
                    let value =
                        super::claude_usage(executable, &ctx.env, ctx.clock.clone(), &cancel)
                            .await
                            .map_err(|e| {
                                failure(if matches!(e, AgentError::Cancelled) {
                                    UsageErrorCode::Cancelled
                                } else {
                                    UsageErrorCode::InvalidResponse
                                })
                            })?;
                    super::normalize(Vendor::ClaudeCode, &value, ctx.clock.now())
                        .map_err(|_| failure(UsageErrorCode::InvalidResponse))
                }
                ClaudeUsageStrategy::OAuthApi => oauth(ctx, cancel).await,
            }
        })
    }
}

async fn oauth(
    ctx: &UsageContext,
    cancel: CancellationToken,
) -> Result<SubscriptionUsage, UsageFetchError> {
    if cancel.is_cancelled() {
        return Err(failure(UsageErrorCode::Cancelled));
    }
    let base = ctx
        .env
        .get("CLAUDE_CONFIG_DIR")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            ctx.env
                .get("HOME")
                .filter(|v| !v.is_empty())
                .map(|v| PathBuf::from(v).join(".claude"))
        })
        .ok_or_else(|| failure(UsageErrorCode::CredentialsMissing))?;
    let data = ctx
        .files
        .read_claude_credentials(
            &base,
            &ctx.env,
            ctx.allow_macos_keychain,
            ctx.commands.as_ref(),
            cancel.clone(),
        )
        .await?;
    let data = SecretString::new(
        String::from_utf8(data).map_err(|_| failure(UsageErrorCode::CredentialsUnreadable))?,
    );
    let json: Value = serde_json::from_str(data.expose_secret())
        .map_err(|_| failure(UsageErrorCode::CredentialsUnreadable))?;
    let credential = json
        .get("claudeAiOauth")
        .and_then(Value::as_object)
        .ok_or_else(|| failure(UsageErrorCode::CredentialsUnreadable))?;
    let token = SecretString::new(
        credential
            .get("accessToken")
            .and_then(Value::as_str)
            .filter(|v| !v.is_empty())
            .ok_or_else(|| failure(UsageErrorCode::CredentialsUnreadable))?,
    );
    if credential
        .get("expiresAt")
        .and_then(Value::as_f64)
        .is_some_and(|expiry| expiry <= ctx.clock.now().timestamp_millis() as f64)
    {
        return Err(failure(UsageErrorCode::TokenExpired));
    }
    let plan = credential
        .get("subscriptionType")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let auth = SecretString::new(format!("Bearer {}", token.expose_secret()));
    let mut header = HeaderValue::from_str(auth.expose_secret())
        .map_err(|_| failure(UsageErrorCode::CredentialsUnreadable))?;
    header.set_sensitive(true);
    let mut headers = HeaderMap::new();
    headers.insert(AUTHORIZATION, header);
    headers.insert(
        "anthropic-beta",
        HeaderValue::from_static("oauth-2025-04-20"),
    );
    let response = ctx
        .http
        .send_buffered_to(
            HttpRequest {
                method: Method::GET,
                url: "https://api.anthropic.com/api/oauth/usage".into(),
                headers,
                body: Default::default(),
                timeout: Some(ctx.timeout),
            },
            Destination::Public,
            1_048_576,
            &cancel,
        )
        .await
        .map_err(|err| {
            failure(match err {
                TransportFailure::Cancelled => UsageErrorCode::Cancelled,
                _ => UsageErrorCode::NetworkError,
            })
        })?;
    if response.status != 200 {
        return Err(failure(match response.status {
            401 | 403 => UsageErrorCode::Unauthorized,
            429 => UsageErrorCode::RateLimited,
            _ => UsageErrorCode::HttpError,
        }));
    }
    let body: Value = serde_json::from_slice(&response.body)
        .map_err(|_| failure(UsageErrorCode::InvalidResponse))?;
    parse_claude_oauth(&body, plan, ctx.clock.now())
}

/// Normalizes the Claude OAuth usage response.
pub fn parse_claude_oauth(
    body: &Value,
    plan_tier: Option<String>,
    now: chrono::DateTime<chrono::Utc>,
) -> Result<SubscriptionUsage, UsageFetchError> {
    let obj = body
        .as_object()
        .ok_or_else(|| failure(UsageErrorCode::InvalidResponse))?;
    let mut windows = Vec::new();
    for (key, minutes, kind) in [
        ("five_hour", 300, UsageWindowKind::FiveHour),
        ("seven_day", 10_080, UsageWindowKind::Weekly),
    ] {
        let Some(value) = obj.get(key).filter(|v| !v.is_null()) else {
            continue;
        };
        let item = value
            .as_object()
            .ok_or_else(|| failure(UsageErrorCode::InvalidResponse))?;
        let Some(utilization) = item.get("utilization").filter(|v| !v.is_null()) else {
            continue;
        };
        let pct = utilization
            .as_f64()
            .filter(|v| v.is_finite() && *v >= 0.0)
            .ok_or_else(|| failure(UsageErrorCode::InvalidResponse))?;
        windows.push(UsageWindow {
            kind,
            minutes,
            window_seconds: minutes * 60,
            utilization_pct: pct,
            remaining_pct: (100.0 - pct).clamp(0.0, 100.0),
            used: None,
            limit: None,
            resets_at: item
                .get("resets_at")
                .and_then(Value::as_str)
                .map(str::to_owned),
            limit_hit: pct >= 100.0,
        });
    }
    let credits = obj
        .get("extra_usage")
        .and_then(Value::as_object)
        .and_then(|extra| {
            extra
                .get("is_enabled")
                .and_then(Value::as_bool)
                .map(|enabled| {
                    let used = extra
                        .get("used_credits")
                        .and_then(Value::as_f64)
                        .map(|v| v / 100.0);
                    let limit = extra
                        .get("monthly_limit")
                        .and_then(Value::as_f64)
                        .map(|v| v / 100.0);
                    UsageCredits {
                        unit: CreditUnit::Usd,
                        enabled,
                        unlimited: false,
                        used,
                        limit,
                        balance: None,
                        used_percent: extra.get("utilization").and_then(Value::as_f64).or_else(
                            || {
                                used.zip(limit)
                                    .filter(|(_, limit)| *limit > 0.0)
                                    .map(|(used, limit)| used / limit * 100.0)
                            },
                        ),
                        resets_at: None,
                    }
                })
        });
    if windows.is_empty() && credits.is_none() {
        return Err(failure(UsageErrorCode::InvalidResponse));
    }
    let limit_hit = windows.iter().any(|w| w.limit_hit);
    let next_reset_at = super::earliest_reset_at(&windows);
    Ok(SubscriptionUsage {
        vendor: Vendor::ClaudeCode,
        plan_tier,
        status: if limit_hit {
            UsageStatus::LimitHit
        } else {
            UsageStatus::Available
        },
        limit_hit,
        next_reset_at,
        windows,
        credits,
        source: UsageSource::OAuthApi,
        captured_at: now,
        error_code: None,
    })
}
