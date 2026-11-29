#![cfg(unix)]

use std::{os::unix::fs::PermissionsExt, sync::Arc};

use noko_ai_agents::{
    core::{AgentError, EnvMap, Vendor},
    utilities::usage::{UsageWindowKind, subscription_usage},
};
use tokio_util::sync::CancellationToken;

fn mock_script(body: &str) -> (tempfile::TempDir, String) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("vendor");
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executable = path.to_string_lossy().into_owned();
    (dir, executable)
}

#[tokio::test]
async fn usage_checks_protocol_before_capability_or_spawn() {
    let env = EnvMap::new();
    let call = |vendor, version: &'static str| {
        subscription_usage(
            vendor,
            version,
            Some("/nonexistent"),
            &env,
            Arc::new(noko_clock::SystemClock),
            CancellationToken::new(),
        )
    };
    assert!(matches!(
        call(Vendor::OpenAi, "2.0").await,
        Err(AgentError::UnsupportedProtocolVersion(_))
    ));
    for vendor in Vendor::ALL.into_iter().filter(|v| !v.supports_usage()) {
        assert!(matches!(
            call(vendor, "1.0").await,
            Err(AgentError::UnsupportedCapability { code: -32040, .. })
        ));
    }
}

#[tokio::test]
async fn claude_usage_queries_stdio_and_classifies_windows() {
    let (_dir, executable) = mock_script(
        r#"
IFS= read -r request
case "$request" in *'"type":"control_request"'*) ;; *) exit 4;; esac
case "$request" in *'"subtype":"get_usage"'*) ;; *) exit 4;; esac
printf '%s\n' '{"type":"control_response","response":{"windows":[{"minutes":300,"utilization":30,"resetsAt":"2026-01-02T00:00:00Z"},{"minutes":10080,"utilization":100,"resetsAt":"2026-01-03T00:00:00Z"},{"minutes":60,"utilization":12,"resetsAt":"2026-01-01T00:00:00Z"}]}}'
"#,
    );
    let usage = subscription_usage(
        Vendor::ClaudeCode,
        "1.0",
        Some(&executable),
        &EnvMap::new(),
        Arc::new(noko_clock::SystemClock),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(usage.vendor, Vendor::ClaudeCode);
    assert!(usage.limit_hit);
    assert_eq!(usage.next_reset_at.as_deref(), Some("2026-01-01T00:00:00Z"));
    assert_eq!(
        usage
            .windows
            .iter()
            .map(|w| w.kind.clone())
            .collect::<Vec<_>>(),
        vec![
            UsageWindowKind::FiveHour,
            UsageWindowKind::Weekly,
            UsageWindowKind::Other(60)
        ]
    );
}

#[tokio::test]
async fn codex_usage_queries_appserver_and_normalizes_rate_limits() {
    let (_dir, executable) = mock_script(
        r#"
[ "$1" = app-server ] || exit 3
IFS= read -r first
case "$first" in *'"method":"initialize"'*) ;; *) exit 4;; esac
printf '%s\n' '{"id":0,"result":{}}'
IFS= read -r initialized
case "$initialized" in *initialized*) ;; *) exit 5;; esac
IFS= read -r second
case "$second" in *account/rateLimits/read*) ;; *) exit 6;; esac
printf '%s\n' '{"id":1,"result":{"rateLimits":{"primary":{"windowDurationMins":300,"usedPercent":25,"resetsAt":"2026-01-01T00:00:00Z"},"secondary":{"windowDurationMins":10080,"usedPercent":90,"resetsAt":"2026-01-02T00:00:00Z"}}}}'
while IFS= read -r line; do :; done
"#,
    );
    let mut env = EnvMap::new();
    env.insert("CODEX_HOME".into(), "/nonexistent/no-credentials".into());
    let usage = subscription_usage(
        Vendor::Codex,
        "1.0",
        Some(&executable),
        &env,
        Arc::new(noko_clock::SystemClock),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(usage.vendor, Vendor::Codex);
    assert!(!usage.limit_hit);
    assert_eq!(usage.next_reset_at.as_deref(), Some("2026-01-01T00:00:00Z"));
    assert_eq!(usage.windows.len(), 2);
    assert!(
        usage
            .windows
            .iter()
            .any(|w| w.kind == UsageWindowKind::FiveHour && w.utilization_pct == 25.0)
    );
    assert!(
        usage
            .windows
            .iter()
            .any(|w| w.kind == UsageWindowKind::Weekly && w.utilization_pct == 90.0)
    );
}

#[tokio::test]
async fn reset_times_are_ordered_as_instants_and_keep_original_values() {
    let (_dir, executable) = mock_script(
        r#"
IFS= read -r request
printf '%s\n' '{"type":"control_response","response":{"windows":[{"minutes":300,"utilization":20,"resetsAt":100},{"minutes":10080,"utilization":10,"resetsAt":99},{"minutes":60,"utilization":5,"resetsAt":"1970-01-01T01:01:40+01:00"}]}}'
"#,
    );
    let usage = subscription_usage(
        Vendor::ClaudeCode,
        "1.0",
        Some(&executable),
        &EnvMap::new(),
        Arc::new(noko_clock::SystemClock),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(usage.next_reset_at.as_deref(), Some("99"));
    assert_eq!(usage.windows[0].resets_at.as_deref(), Some("100"));
    assert_eq!(
        usage.windows[2].resets_at.as_deref(),
        Some("1970-01-01T01:01:40+01:00")
    );
}
