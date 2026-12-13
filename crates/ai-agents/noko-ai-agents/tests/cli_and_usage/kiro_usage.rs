use chrono::{TimeZone, Utc};
use noko_ai_agents::utilities::usage::{
    UsageErrorCode, UsageStatus, UsageWindowKind,
    kiro::{classify_kiro_error, parse_kiro_usage_text, strip_ansi},
};

#[test]
fn zero_capacity_and_normal_credits() {
    let now = Utc.timestamp_opt(0, 0).single().unwrap();
    for (input, expected_percent) in [
        ("Trial credits: 0/0", None),
        ("Credits (0 of 0 covered in plan), 0%", Some(0.0)),
    ] {
        let usage = parse_kiro_usage_text(input, now).unwrap();
        let credits = usage.credits.unwrap();
        assert_eq!(
            (
                credits.used,
                credits.limit,
                credits.balance,
                credits.used_percent
            ),
            (Some(0.0), Some(0.0), Some(0.0), expected_percent)
        );
        assert_eq!(usage.status, UsageStatus::LimitHit);
        assert_eq!(usage.windows[0].kind, UsageWindowKind::BillingCycle);
        assert_eq!(
            (
                usage.windows[0].utilization_pct,
                usage.windows[0].remaining_pct,
                usage.windows[0].limit_hit
            ),
            (100.0, 0.0, true)
        );
    }
    let usage = parse_kiro_usage_text("Trial credits: 25/100", now).unwrap();
    assert_eq!(usage.credits.unwrap().used_percent, Some(25.0));
    assert_eq!(
        (
            usage.windows[0].utilization_pct,
            usage.windows[0].remaining_pct,
            usage.status
        ),
        (25.0, 75.0, UsageStatus::Available)
    );
}

#[test]
fn ansi_primary_and_error_classification() {
    let now = Utc.timestamp_opt(0, 0).single().unwrap();
    let raw = "\x1b[32mCredits (50 of 100 covered in plan), 50%\x1b[0m\nBonus credits: 1/10";
    assert!(strip_ansi(raw).starts_with("Credits"));
    assert_eq!(
        parse_kiro_usage_text(raw, now)
            .unwrap()
            .credits
            .unwrap()
            .used_percent,
        Some(50.0)
    );
    assert_eq!(
        classify_kiro_error("kiro-cli login"),
        UsageErrorCode::CredentialsMissing
    );
    assert_eq!(classify_kiro_error("401"), UsageErrorCode::Unauthorized);
    assert_eq!(classify_kiro_error("429"), UsageErrorCode::RateLimited);
    assert!(parse_kiro_usage_text("Credits (0 of 0 covered in plan), NaN%", now).is_err());
}
