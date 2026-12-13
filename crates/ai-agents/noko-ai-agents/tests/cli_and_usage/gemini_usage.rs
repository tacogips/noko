use chrono::{TimeZone, Utc};
use noko_ai_agents::{
    core::{EnvMap, Vendor},
    utilities::usage::{
        SubscriptionUsageProvider, UsageContext, UsageStatus,
        gemini::{GeminiUsageProvider, parse_gemini_status_json},
    },
};
use noko_clock::FakeClock;
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

#[test]
fn normalizes_windows_and_injected_clock() {
    let now = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let value = serde_json::json!({"product":"antigravity", "plan_tier":"pro", "quota": {"gemini-5h":{"remaining_fraction":0.25,"reset_in_seconds":60},"gemini-weekly":{"disabled":true}}});
    let usage = parse_gemini_status_json(Vendor::Gemini, &value, now).unwrap();
    assert_eq!(usage.status, UsageStatus::Available);
    assert_eq!(usage.windows.len(), 1);
    assert_eq!(usage.windows[0].utilization_pct, 75.0);
    assert_eq!(
        usage.windows[0].resets_at.as_deref(),
        Some("2025-01-01T00:01:00+00:00")
    );
    assert!(
        !noko_ai_agents::utilities::usage::gemini::is_valid_antigravity_status(
            &serde_json::json!({"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":2.0}}})
        )
    );
}

#[cfg(unix)]
#[tokio::test]
async fn live_status_file_returns_before_child_exit() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("agy");
    std::fs::write(&script, "#!/bin/sh\nprintf '%s' $$ > \"$FIXTURE_PID\"\nprintf '%s' '{\"product\":\"antigravity\",\"quota\":{\"gemini-5h\":{\"remaining_fraction\":0.5}}}' > status.tmp\n/bin/mv status.tmp status.json\n/bin/sleep 60\n").unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut ctx = UsageContext::new(EnvMap::new(), Arc::new(noko_clock::SystemClock));
    ctx.executable_override = Some(script.to_string_lossy().into_owned());
    let pid_path = dir.path().join("pid");
    ctx.env.insert(
        "FIXTURE_PID".into(),
        pid_path.to_string_lossy().into_owned(),
    );
    for vendor in [Vendor::Gemini, Vendor::Antigravity] {
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(3),
            GeminiUsageProvider::new(vendor).fetch(&ctx, CancellationToken::new()),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(result.vendor, vendor);
        assert_eq!(result.windows[0].remaining_pct, 50.0);
        let pid = std::fs::read_to_string(&pid_path).unwrap().parse().unwrap();
        assert!(
            rustix::process::test_kill_process(rustix::process::Pid::from_raw(pid).unwrap())
                .is_err()
        );
    }
}

#[cfg(unix)]
fn fixture(body: &str) -> (tempfile::TempDir, UsageContext) {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("agy");
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut ctx = UsageContext::new(EnvMap::new(), Arc::new(noko_clock::SystemClock));
    ctx.executable_override = Some(path.to_string_lossy().into_owned());
    ctx.timeout = std::time::Duration::from_secs(1);
    (dir, ctx)
}

#[cfg(unix)]
#[tokio::test]
async fn fast_exit_stdout_fallback() {
    let (_dir, mut ctx) = fixture(
        r#"printf '%s' '{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25,"reset_in_seconds":60}}}'"#,
    );
    ctx.clock = Arc::new(FakeClock::new(
        Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap(),
    ));
    let usage = GeminiUsageProvider::new(Vendor::Gemini)
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(usage.windows[0].remaining_pct, 25.0);
    assert_eq!(
        usage.windows[0].resets_at.as_deref(),
        Some("2025-01-01T00:01:00+00:00")
    );
}

#[cfg(unix)]
#[tokio::test]
async fn oversized_status_is_rejected() {
    let (dir, mut ctx) = fixture("/bin/cp \"$FIXTURE_STATUS\" status.json\n/bin/sleep 60");
    let status = dir.path().join("large.json");
    std::fs::write(&status, vec![b' '; 1_048_577]).unwrap();
    ctx.env.insert(
        "FIXTURE_STATUS".into(),
        status.to_string_lossy().into_owned(),
    );
    let error = GeminiUsageProvider::new(Vendor::Gemini)
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap_err();
    assert_eq!(
        error.code,
        noko_ai_agents::utilities::usage::UsageErrorCode::InvalidResponse
    );
}

#[cfg(unix)]
#[tokio::test]
async fn stalled_probe_times_out_and_cancels() {
    let (dir, mut ctx) = fixture("printf '%s' $$ > \"$FIXTURE_PID\"\n/bin/sleep 60");
    let pid_path = dir.path().join("pid");
    ctx.env.insert(
        "FIXTURE_PID".into(),
        pid_path.to_string_lossy().into_owned(),
    );
    let error = GeminiUsageProvider::new(Vendor::Gemini)
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap_err();
    assert_eq!(
        error.code,
        noko_ai_agents::utilities::usage::UsageErrorCode::Timeout
    );
    let pid = std::fs::read_to_string(&pid_path).unwrap().parse().unwrap();
    assert!(
        rustix::process::test_kill_process(rustix::process::Pid::from_raw(pid).unwrap()).is_err()
    );
    std::fs::remove_file(&pid_path).unwrap();
    let cancel = CancellationToken::new();
    let later = cancel.clone();
    let trigger = tokio::spawn(async move {
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        later.cancel();
    });
    let error = GeminiUsageProvider::new(Vendor::Gemini)
        .fetch(&ctx, cancel)
        .await
        .unwrap_err();
    trigger.await.unwrap();
    assert_eq!(
        error.code,
        noko_ai_agents::utilities::usage::UsageErrorCode::Cancelled
    );
    let pid = std::fs::read_to_string(&pid_path).unwrap().parse().unwrap();
    assert!(
        rustix::process::test_kill_process(rustix::process::Pid::from_raw(pid).unwrap()).is_err()
    );
}

#[cfg(unix)]
#[tokio::test]
async fn noisy_probe_still_polls_status() {
    let (_dir, ctx) = fixture(
        "printf '%s' '{\"product\":\"antigravity\",\"quota\":{\"gemini-5h\":{\"remaining_fraction\":0.5}}}' > status.tmp\n/bin/mv status.tmp status.json\nwhile :; do printf 'noise\\n'; /bin/sleep 0.01; done",
    );
    let usage = GeminiUsageProvider::new(Vendor::Gemini)
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(usage.windows[0].remaining_pct, 50.0);
}
