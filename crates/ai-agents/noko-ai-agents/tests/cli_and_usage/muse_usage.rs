use chrono::{TimeZone, Utc};
use noko_ai_agents::utilities::usage::{
    UsageErrorCode, UsageSource, UsageStatus, UsageWindowKind,
    muse::{classify_muse_error, parse_muse_usage_json},
};

#[test]
fn allowance_normalizes_windows_and_timestamps() {
    let now = Utc.timestamp_opt(1_700_000_000, 0).single().unwrap();
    let result = parse_muse_usage_json(r#"{"allowance":{"planType":"pro","observedAtMs":1700000000000,"fiveHour":{"usedPercent":25,"resetsAtMs":1700003600000},"weekly":{"used_percent":110,"resets_at":1700604800}}}"#, now).unwrap();
    assert_eq!(result.plan_tier.as_deref(), Some("pro"));
    assert_eq!(result.source, UsageSource::CliJson);
    assert_eq!(result.captured_at, now);
    assert_eq!(result.status, UsageStatus::LimitHit);
    assert_eq!(result.windows[0].kind, UsageWindowKind::FiveHour);
    assert_eq!(result.windows[0].remaining_pct, 75.0);
    assert_eq!(
        result.windows[0].resets_at.as_deref(),
        Some("2023-11-14T23:13:20+00:00")
    );
    assert_eq!(result.windows[1].remaining_pct, 0.0);
    assert!(result.windows[1].limit_hit);
    assert_eq!(result.windows[1].window_seconds, 604_800);
    let alternate = parse_muse_usage_json(r#"{"allowance":{"plan_type":" team ","observed_at":"2023-11-14T22:13:20Z","window":{"used_percent":0,"resetsAt":"2023-11-14T23:13:20Z"}}}"#, now).unwrap();
    assert_eq!(alternate.plan_tier.as_deref(), Some("team"));
    assert_eq!(alternate.captured_at, now);
    assert_eq!(alternate.windows[0].resets_at, result.windows[0].resets_at);
}

#[test]
fn no_usage_defaults_and_error_reasons() {
    let now = Utc.timestamp_opt(1_700_000_000, 0).single().unwrap();
    let result = parse_muse_usage_json(r#"{"reason":"server_sent_no_usage"}"#, now).unwrap();
    assert_eq!(result.status, UsageStatus::Available);
    assert_eq!(result.windows.len(), 2);
    assert!(
        result
            .windows
            .iter()
            .all(|w| w.utilization_pct == 0.0 && w.remaining_pct == 100.0 && w.resets_at.is_none())
    );
    for (reason, code) in [
        ("not_logged_in", UsageErrorCode::CredentialsMissing),
        ("api_key", UsageErrorCode::CredentialsMissing),
        ("no_allowance", UsageErrorCode::CredentialsMissing),
        ("unauthorized", UsageErrorCode::Unauthorized),
        ("token_expired", UsageErrorCode::Unauthorized),
        ("rate_limit_exceeded", UsageErrorCode::RateLimited),
        ("429", UsageErrorCode::RateLimited),
    ] {
        let payload = format!(r#"{{"reason":"{reason}"}}"#);
        assert_eq!(parse_muse_usage_json(&payload, now).unwrap_err().code, code);
    }
}

#[test]
fn invalid_usage_and_failure_classification() {
    let now = Utc.timestamp_opt(1_700_000_000, 0).single().unwrap();
    for raw in [
        r#"{"allowance":{}}"#,
        r#"{"allowance":{"window":{"usedPercent":-1}}}"#,
        r#"{"allowance":{"window":{"usedPercent":"NaN"}}}"#,
        "invalid",
    ] {
        assert_eq!(
            parse_muse_usage_json(raw, now).unwrap_err().code,
            UsageErrorCode::InvalidResponse
        );
    }
    for (text, expected) in [
        ("429 rate limit", UsageErrorCode::RateLimited),
        ("401 unauthorized", UsageErrorCode::Unauthorized),
        ("run muse login", UsageErrorCode::CredentialsMissing),
        ("garbage", UsageErrorCode::InvalidResponse),
    ] {
        assert_eq!(classify_muse_error(text), expected);
    }
}
