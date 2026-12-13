use chrono::{TimeZone, Utc};
use noko_ai_agents::{
    core::EnvMap,
    driver::httpturn::{
        BufferedHttpResponse, Destination, HttpRequest, StreamingHttpResponse,
        StreamingHttpTransport, TransportFailure,
    },
    executor::BoxFuture,
    utilities::usage::{
        ClaudeUsageStrategy, CreditUnit, SubscriptionUsageProvider, UsageContext, UsageErrorCode,
        UsageFetchError, UsageFileReader, UsageSource, claude::ClaudeUsageProvider,
    },
};
use noko_clock::FakeClock;
use std::{
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

struct Files(&'static str);
impl UsageFileReader for Files {
    fn read_bounded(&self, path: &Path, max_bytes: usize) -> Result<Vec<u8>, UsageFetchError> {
        assert_eq!(path, Path::new("/fixture/.claude/.credentials.json"));
        assert_eq!(max_bytes, 1_048_576);
        Ok(self.0.as_bytes().to_vec())
    }
    fn list_jsonl_by_mtime_desc(
        &self,
        _: &Path,
        _: usize,
    ) -> Result<Vec<PathBuf>, UsageFetchError> {
        unreachable!()
    }
}
struct Http(AtomicUsize);
impl StreamingHttpTransport for Http {
    fn send_buffered<'a>(
        &'a self,
        _: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        unreachable!()
    }
    fn send_streaming<'a>(
        &'a self,
        _: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        unreachable!()
    }
    fn send_buffered_to<'a>(
        &'a self,
        req: HttpRequest,
        destination: Destination,
        limit: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            assert_eq!(destination, Destination::Public);
            assert_eq!(limit, 1_048_576);
            assert_eq!(req.url, "https://api.anthropic.com/api/oauth/usage");
            assert_eq!(req.headers["authorization"], "Bearer fixture-token");
            assert!(req.headers["authorization"].is_sensitive());
            Ok(BufferedHttpResponse { status: 200, headers: Default::default(), body: br#"{"five_hour":{"utilization":25},"extra_usage":{"is_enabled":true,"used_credits":250,"monthly_limit":1000}}"#.to_vec() })
        })
    }
}

#[tokio::test]
async fn claude_oauth_uses_injected_dependencies_and_normalizes_credits() {
    let now = Utc.timestamp_opt(1_700_000_000, 0).single().unwrap();
    let mut env = EnvMap::new();
    env.insert("HOME".into(), "/fixture".into());
    let mut ctx = UsageContext::new(env, Arc::new(FakeClock::new(now)));
    ctx.claude_strategy = ClaudeUsageStrategy::OAuthApi;
    ctx.files = Arc::new(Files(
        r#"{"claudeAiOauth":{"accessToken":"fixture-token","expiresAt":1800000000000,"subscriptionType":"pro"}}"#,
    ));
    let http = Arc::new(Http(AtomicUsize::new(0)));
    ctx.http = http.clone();
    let result = ClaudeUsageProvider
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.source, UsageSource::OAuthApi);
    assert_eq!(result.plan_tier.as_deref(), Some("pro"));
    assert_eq!(result.windows[0].remaining_pct, 75.0);
    let credits = result.credits.unwrap();
    assert_eq!(credits.unit, CreditUnit::Usd);
    assert_eq!(credits.used, Some(2.5));
    assert_eq!(credits.limit, Some(10.0));
    assert_eq!(credits.used_percent, Some(25.0));
    assert_eq!(http.0.load(Ordering::SeqCst), 1);
    ctx.files = Arc::new(Files(
        r#"{"claudeAiOauth":{"accessToken":"fixture-token","expiresAt":1600000000000}}"#,
    ));
    let err = ClaudeUsageProvider
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap_err();
    assert_eq!(err.code, UsageErrorCode::TokenExpired);
    assert!(!err.to_string().contains("fixture-token"));
    assert_eq!(http.0.load(Ordering::SeqCst), 1);
}

struct CodexFiles;
impl UsageFileReader for CodexFiles {
    fn read_bounded(&self, path: &Path, _: usize) -> Result<Vec<u8>, UsageFetchError> {
        match path.file_name().and_then(|s| s.to_str()) {
            Some("auth.json") => Ok(br#"{"tokens":{"access_token":"fixture-token","account_id":"fixture-account"}}"#.to_vec()),
            Some("fixture.jsonl") => Ok(br#"{"type":"event_msg","timestamp":"2023-11-14T22:13:20Z","payload":{"type":"token_count","rate_limits":{"primary":{"window_minutes":300,"used_percent":25,"resets_at":1700000300},"secondary":{"window_minutes":10080,"used_percent":99,"resets_at":1699999999}}}}"#.to_vec()),
            _ => panic!("unexpected fixture path"),
        }
    }
    fn list_jsonl_by_mtime_desc(
        &self,
        _: &Path,
        max: usize,
    ) -> Result<Vec<PathBuf>, UsageFetchError> {
        assert_eq!(max, 10);
        Ok(vec![PathBuf::from("/fixture/fixture.jsonl")])
    }
}
struct CodexHttp(u16);
impl StreamingHttpTransport for CodexHttp {
    fn send_buffered<'a>(
        &'a self,
        _: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        unreachable!()
    }
    fn send_streaming<'a>(
        &'a self,
        _: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        unreachable!()
    }
    fn send_buffered_to<'a>(
        &'a self,
        req: HttpRequest,
        destination: Destination,
        cap: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            assert_eq!(destination, Destination::Public);
            assert_eq!(cap, 1_048_576);
            assert_eq!(req.url, "https://chatgpt.com/backend-api/wham/usage");
            assert!(req.headers["authorization"].is_sensitive());
            assert!(req.headers["chatgpt-account-id"].is_sensitive());
            Ok(BufferedHttpResponse { status: self.0, headers: Default::default(), body: br#"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":18000,"reset_at":1700000300}}}"#.to_vec() })
        })
    }
}
#[tokio::test]
async fn codex_wham_and_stale_fallback_use_injected_dependencies() {
    use noko_ai_agents::utilities::usage::{
        CodexUsageStrategy, UsageStatus, codex::CodexUsageProvider,
    };
    let mut env = EnvMap::new();
    env.insert("CODEX_HOME".into(), "/fixture".into());
    let mut ctx = UsageContext::new(
        env,
        Arc::new(FakeClock::new(
            Utc.timestamp_opt(1_700_000_000, 0).single().unwrap(),
        )),
    );
    ctx.codex_strategy = CodexUsageStrategy::WhamApiWithFallback;
    ctx.files = Arc::new(CodexFiles);
    ctx.http = Arc::new(CodexHttp(200));
    let live = CodexUsageProvider
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(live.plan_tier.as_deref(), Some("plus"));
    assert_eq!(live.windows[0].remaining_pct, 75.0);
    ctx.http = Arc::new(CodexHttp(500));
    let fallback = CodexUsageProvider
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(fallback.source, UsageSource::SessionFallback);
    assert_eq!(fallback.status, UsageStatus::Stale);
    assert_eq!(fallback.windows.len(), 1);
    assert_eq!(fallback.windows[0].utilization_pct, 25.0);
}

struct CommandFixture(std::sync::Mutex<Vec<Vec<String>>>);
impl noko_ai_agents::utilities::usage::UsageCommandRunner for CommandFixture {
    fn run<'a>(
        &'a self,
        spec: noko_ai_agents::utilities::usage::UsageCommandSpec,
        _: CancellationToken,
    ) -> BoxFuture<'a, Result<noko_ai_agents::utilities::usage::UsageCommandOutput, UsageFetchError>>
    {
        Box::pin(async move {
            self.0.lock().unwrap().push(spec.args.clone());
            let first_kiro = spec.args.iter().any(|a| a == "--v2");
            let is_muse = spec.args.first().is_some_and(|a| a == "usage");
            Ok(noko_ai_agents::utilities::usage::UsageCommandOutput {
                success: !first_kiro,
                exit_code: Some(i32::from(first_kiro)),
                stdout: if first_kiro {
                    Vec::new()
                } else if is_muse {
                    br#"{"reason":"server_sent_no_usage"}"#.to_vec()
                } else {
                    b"Trial credits: 0/0".to_vec()
                },
                stderr: if first_kiro {
                    b"unrecognized option \x1b[31m--v2\x1b[0m".to_vec()
                } else {
                    Vec::new()
                },
                status_file: None,
            })
        })
    }
}
#[tokio::test]
async fn muse_command_and_kiro_retry_use_injected_runner() {
    use noko_ai_agents::utilities::usage::{
        UsageStatus, kiro::KiroUsageProvider, muse::MuseUsageProvider,
    };
    let mut ctx = UsageContext::new(
        EnvMap::new(),
        Arc::new(FakeClock::new(Utc.timestamp_opt(0, 0).single().unwrap())),
    );
    let commands = Arc::new(CommandFixture(std::sync::Mutex::new(Vec::new())));
    ctx.commands = commands.clone();
    ctx.executable_override = Some("fixture".into());
    let muse = MuseUsageProvider
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(muse.windows.len(), 2);
    let kiro = KiroUsageProvider
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(kiro.status, UsageStatus::LimitHit);
    assert_eq!(
        *commands.0.lock().unwrap(),
        vec![
            vec!["usage", "--json"],
            vec!["chat", "--v2", "--no-interactive", "/usage"],
            vec!["chat", "--no-interactive", "/usage"]
        ]
    );
}

#[tokio::test]
async fn codex_fallback_reads_recent_record_from_large_session() {
    use noko_ai_agents::utilities::usage::{
        CodexUsageStrategy, UsageStatus, codex::CodexUsageProvider,
    };
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("auth.json"),
        br#"{"tokens":{"access_token":"fixture-token","account_id":"fixture-account"}}"#,
    )
    .unwrap();
    let sessions = dir.path().join("sessions");
    std::fs::create_dir(&sessions).unwrap();
    let mut data = vec![b'x'; 1_100_000];
    data.extend_from_slice(br#"
{"type":"event_msg","timestamp":"2023-11-14T22:13:20Z","payload":{"type":"token_count","rate_limits":{"primary":{"window_minutes":300,"used_percent":25,"resets_at":1700000300}}}}
"#);
    std::fs::write(sessions.join("large.jsonl"), data).unwrap();
    let mut env = EnvMap::new();
    env.insert(
        "CODEX_HOME".into(),
        dir.path().to_string_lossy().into_owned(),
    );
    let mut ctx = UsageContext::new(
        env,
        Arc::new(FakeClock::new(
            Utc.timestamp_opt(1_700_000_000, 0).single().unwrap(),
        )),
    );
    ctx.codex_strategy = CodexUsageStrategy::WhamApiWithFallback;
    ctx.http = Arc::new(CodexHttp(500));
    let fallback = CodexUsageProvider
        .fetch(&ctx, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(fallback.status, UsageStatus::Stale);
    assert_eq!(fallback.windows[0].utilization_pct, 25.0);
}

#[test]
fn default_registry_covers_exactly_supported_vendors() {
    use noko_ai_agents::{core::Vendor, utilities::usage::UsageRegistry};
    let registry = UsageRegistry::default_providers();
    let supported = [
        Vendor::ClaudeCode,
        Vendor::Codex,
        Vendor::Gemini,
        Vendor::Antigravity,
        Vendor::KiroAcp,
        Vendor::MuseAcp,
    ];
    for vendor in Vendor::ALL {
        let provider = registry.get(vendor);
        assert_eq!(
            provider.is_some(),
            supported.contains(&vendor),
            "{vendor:?}"
        );
        if let Some(provider) = provider {
            assert_eq!(provider.vendor(), vendor);
        }
    }
}

struct EmptyWham;
impl StreamingHttpTransport for EmptyWham {
    fn send_buffered<'a>(
        &'a self,
        _: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        unreachable!()
    }
    fn send_streaming<'a>(
        &'a self,
        _: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        unreachable!()
    }
    fn send_buffered_to<'a>(
        &'a self,
        _: HttpRequest,
        _: Destination,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async {
            Ok(BufferedHttpResponse {
                status: 200,
                headers: Default::default(),
                body: b"{}".to_vec(),
            })
        })
    }
}
struct CodexNoFallback;
impl UsageFileReader for CodexNoFallback {
    fn read_bounded(&self, _: &Path, _: usize) -> Result<Vec<u8>, UsageFetchError> {
        Ok(
            br#"{"tokens":{"access_token":"fixture-token","account_id":"fixture-account"}}"#
                .to_vec(),
        )
    }
    fn list_jsonl_by_mtime_desc(
        &self,
        _: &Path,
        _: usize,
    ) -> Result<Vec<PathBuf>, UsageFetchError> {
        Ok(Vec::new())
    }
}
#[tokio::test]
async fn empty_claude_and_codex_payloads_are_invalid() {
    use noko_ai_agents::utilities::usage::{
        CodexUsageStrategy, claude::parse_claude_oauth, codex::CodexUsageProvider,
    };
    let now = Utc.timestamp_opt(1_700_000_000, 0).single().unwrap();
    assert_eq!(
        parse_claude_oauth(&serde_json::json!({}), None, now)
            .unwrap_err()
            .code,
        UsageErrorCode::InvalidResponse
    );
    let mut env = EnvMap::new();
    env.insert("CODEX_HOME".into(), "/fixture".into());
    let mut ctx = UsageContext::new(env, Arc::new(FakeClock::new(now)));
    ctx.codex_strategy = CodexUsageStrategy::WhamApiWithFallback;
    ctx.files = Arc::new(CodexNoFallback);
    ctx.http = Arc::new(EmptyWham);
    assert_eq!(
        CodexUsageProvider
            .fetch(&ctx, CancellationToken::new())
            .await
            .unwrap_err()
            .code,
        UsageErrorCode::InvalidResponse
    );
}
