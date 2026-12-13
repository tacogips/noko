//! Subscription usage obtained through the vendor's standard-input protocol.
use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use noko_clock::Clock;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    core::{AgentError, ChildEnvironment, EnvMap, Vendor},
    driver::httpturn::StreamingHttpTransport,
    driver::{
        lineexchange::LineExchange,
        proc::{DEFAULT_KILL_GRACE, MAX_STREAM_LINE_BYTES, ProcessError, ProcessRequest},
    },
    executor::BoxFuture,
};

pub mod claude;
pub mod codex;
pub mod gemini;
pub mod kiro;
pub mod muse;
pub mod runner;

#[derive(Debug, Clone)]
pub struct UsageFetchError {
    pub code: UsageErrorCode,
    pub message: String,
}

impl std::fmt::Display for UsageFetchError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}
impl std::error::Error for UsageFetchError {}

#[derive(Debug, Clone)]
pub struct UsageCommandSpec {
    pub executable: String,
    pub args: Vec<String>,
    pub cwd: Option<PathBuf>,
    pub env: EnvMap,
    pub timeout: Duration,
    pub max_output_bytes: usize,
    pub watch_status_file: Option<PathBuf>,
}

#[derive(Debug, Clone)]
pub struct UsageCommandOutput {
    pub success: bool,
    pub exit_code: Option<i32>,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub status_file: Option<Vec<u8>>,
}

pub trait UsageCommandRunner: Send + Sync {
    fn run<'a>(
        &'a self,
        spec: UsageCommandSpec,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<UsageCommandOutput, UsageFetchError>>;
}

pub trait UsageFileReader: Send + Sync {
    fn read_bounded(&self, path: &Path, max_bytes: usize) -> Result<Vec<u8>, UsageFetchError>;
    fn read_tail_bounded(&self, path: &Path, max_bytes: usize) -> Result<Vec<u8>, UsageFetchError> {
        self.read_bounded(path, max_bytes)
    }
    fn list_jsonl_by_mtime_desc(
        &self,
        dir: &Path,
        max_files: usize,
    ) -> Result<Vec<PathBuf>, UsageFetchError>;
    fn read_claude_credentials<'a>(
        &'a self,
        dir: &'a Path,
        env: &'a EnvMap,
        allow_macos_keychain: bool,
        commands: &'a dyn UsageCommandRunner,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<Vec<u8>, UsageFetchError>> {
        Box::pin(async move {
            #[cfg(target_os = "macos")]
            if allow_macos_keychain {
                let result = commands
                    .run(
                        UsageCommandSpec {
                            executable: "/usr/bin/security".into(),
                            args: vec![
                                "find-generic-password".into(),
                                "-s".into(),
                                "Claude Code-credentials".into(),
                                "-w".into(),
                            ],
                            cwd: None,
                            env: env.clone(),
                            timeout: Duration::from_secs(15),
                            max_output_bytes: 1_048_576,
                            watch_status_file: None,
                        },
                        cancel.clone(),
                    )
                    .await;
                match result {
                    Ok(output) if output.success && !output.stdout.is_empty() => {
                        return Ok(output.stdout);
                    }
                    Err(err) if err.code == UsageErrorCode::Cancelled => return Err(err),
                    _ => {}
                }
            }
            let _ = (env, allow_macos_keychain, commands, cancel);
            self.read_bounded(&dir.join(".credentials.json"), 1_048_576)
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClaudeUsageStrategy {
    CliStdio,
    OAuthApi,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CodexUsageStrategy {
    AppServerStdio,
    WhamApiWithFallback,
}

pub struct UsageContext {
    pub env: EnvMap,
    pub executable_override: Option<String>,
    pub clock: Arc<dyn Clock>,
    pub commands: Arc<dyn UsageCommandRunner>,
    pub files: Arc<dyn UsageFileReader>,
    pub http: Arc<dyn StreamingHttpTransport>,
    pub timeout: Duration,
    pub allow_macos_keychain: bool,
    pub claude_strategy: ClaudeUsageStrategy,
    pub codex_strategy: CodexUsageStrategy,
}

impl UsageContext {
    pub fn new(env: EnvMap, clock: Arc<dyn Clock>) -> Self {
        Self {
            env,
            executable_override: None,
            clock: clock.clone(),
            commands: Arc::new(runner::DefaultUsageCommandRunner::new(clock)),
            files: Arc::new(runner::DefaultUsageFileReader),
            http: Arc::new(crate::driver::httpturn::HttpxTransport::new()),
            timeout: Duration::from_secs(15),
            allow_macos_keychain: false,
            claude_strategy: ClaudeUsageStrategy::CliStdio,
            codex_strategy: CodexUsageStrategy::AppServerStdio,
        }
    }
}

pub trait SubscriptionUsageProvider: Send + Sync {
    fn vendor(&self) -> Vendor;
    fn fetch<'a>(
        &'a self,
        ctx: &'a UsageContext,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<SubscriptionUsage, UsageFetchError>>;
}

#[derive(Default)]
pub struct UsageRegistry {
    providers: Vec<Box<dyn SubscriptionUsageProvider>>,
}
impl UsageRegistry {
    pub fn new(providers: Vec<Box<dyn SubscriptionUsageProvider>>) -> Self {
        Self { providers }
    }
    pub fn get(&self, vendor: Vendor) -> Option<&dyn SubscriptionUsageProvider> {
        self.providers
            .iter()
            .find(|p| p.vendor() == vendor)
            .map(Box::as_ref)
    }
    pub fn default_providers() -> Self {
        Self::new(vec![
            Box::new(claude::ClaudeUsageProvider),
            Box::new(codex::CodexUsageProvider),
            Box::new(muse::MuseUsageProvider),
            Box::new(kiro::KiroUsageProvider),
            Box::new(gemini::GeminiUsageProvider::new(Vendor::Gemini)),
            Box::new(gemini::GeminiUsageProvider::new(Vendor::Antigravity)),
        ])
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UsageWindowKind {
    FiveHour,
    Weekly,
    BillingCycle,
    Other(u64),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UsageStatus {
    Available,
    LimitHit,
    Stale,
    Unauthorized,
    Unavailable,
}

impl UsageStatus {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Available => "available",
            Self::LimitHit => "limit_hit",
            Self::Stale => "stale",
            Self::Unauthorized => "unauthorized",
            Self::Unavailable => "unavailable",
        }
    }
}

impl std::fmt::Display for UsageStatus {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UsageSource {
    CliJson,
    CliStdio,
    CliText,
    OAuthApi,
    SessionFallback,
    Fixture,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CreditUnit {
    Usd,
    Credits,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UsageErrorCode {
    CliMissing,
    CredentialsMissing,
    CredentialsUnreadable,
    TokenExpired,
    Unauthorized,
    RateLimited,
    HttpError,
    NetworkError,
    Timeout,
    InvalidResponse,
    UnsupportedVendor,
    Cancelled,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UsageCredits {
    pub unit: CreditUnit,
    pub enabled: bool,
    pub unlimited: bool,
    pub used: Option<f64>,
    pub limit: Option<f64>,
    pub balance: Option<f64>,
    pub used_percent: Option<f64>,
    pub resets_at: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct UsageWindow {
    pub kind: UsageWindowKind,
    pub minutes: u64,
    pub window_seconds: u64,
    pub utilization_pct: f64,
    pub remaining_pct: f64,
    pub used: Option<f64>,
    pub limit: Option<f64>,
    pub resets_at: Option<String>,
    pub limit_hit: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SubscriptionUsage {
    pub vendor: Vendor,
    pub plan_tier: Option<String>,
    pub status: UsageStatus,
    pub limit_hit: bool,
    pub next_reset_at: Option<String>,
    pub windows: Vec<UsageWindow>,
    pub credits: Option<UsageCredits>,
    pub source: UsageSource,
    pub captured_at: chrono::DateTime<chrono::Utc>,
    pub error_code: Option<UsageErrorCode>,
}

pub type RateLimitSnapshot = SubscriptionUsage;

/// Query a supported CLI vendor without reading credentials or using HTTP.
pub async fn subscription_usage(
    vendor: Vendor,
    protocol_version: &str,
    executable: Option<&str>,
    env: &EnvMap,
    clock: Arc<dyn Clock>,
    cancel: CancellationToken,
) -> Result<SubscriptionUsage, AgentError> {
    if protocol_version != "1.0" {
        return Err(AgentError::UnsupportedProtocolVersion(
            protocol_version.into(),
        ));
    }
    if !vendor.supports_usage() {
        return Err(AgentError::UnsupportedCapability {
            code: -32040,
            message: "subscription usage unsupported".into(),
        });
    }
    let mut ctx = UsageContext::new(env.clone(), clock);
    ctx.executable_override = executable.map(str::to_owned);
    let registry = UsageRegistry::default_providers();
    let provider = registry
        .get(vendor)
        .ok_or_else(|| AgentError::UnsupportedCapability {
            code: -32040,
            message: "subscription usage provider unavailable".into(),
        })?;
    provider
        .fetch(&ctx, cancel)
        .await
        .map_err(|error| match error.code {
            UsageErrorCode::Cancelled => AgentError::Cancelled,
            UsageErrorCode::UnsupportedVendor => AgentError::UnsupportedCapability {
                code: -32040,
                message: error.to_string(),
            },
            UsageErrorCode::CliMissing | UsageErrorCode::Timeout => {
                AgentError::Process(error.to_string())
            }
            _ => AgentError::Protocol {
                code: -32010,
                message: error.to_string(),
            },
        })
}

fn process_error(error: ProcessError) -> AgentError {
    match error {
        ProcessError::Cancelled => AgentError::Cancelled,
        error => AgentError::Process(error.to_string()),
    }
}

async fn claude_usage(
    executable: String,
    env: &EnvMap,
    clock: Arc<dyn Clock>,
    cancel: &CancellationToken,
) -> Result<Value, AgentError> {
    let request = ProcessRequest {
        executable,
        args: vec![
            "--input-format".into(),
            "stream-json".into(),
            "--output-format".into(),
            "stream-json".into(),
            "--verbose".into(),
            "--print".into(),
        ],
        cwd: None,
        env: env.clone(),
        extra_env: ChildEnvironment::new(),
        stdin: None,
        kill_grace: DEFAULT_KILL_GRACE,
        max_stdout_line_bytes: MAX_STREAM_LINE_BYTES,
        max_stderr_line_bytes: MAX_STREAM_LINE_BYTES,
    };
    let mut exchange = LineExchange::spawn(request, clock, noko_redact::Redactor::new())
        .await
        .map_err(process_error)?;
    let mut query =
        json!({"type":"control_request", "request_id":"usage", "request":{"subtype":"get_usage"}});
    query.sort_all_objects();
    let result = async {
        exchange
            .write_line(query.to_string().as_bytes(), cancel)
            .await
            .map_err(process_error)?;
        while let Some(line) = exchange.read_line(cancel).await.map_err(process_error)? {
            let Ok(value) = serde_json::from_slice::<Value>(&line) else {
                continue;
            };
            if value.get("type").and_then(Value::as_str) == Some("control_response") {
                return Ok(value);
            }
        }
        Err(AgentError::Protocol {
            code: -32010,
            message: "usage response missing".into(),
        })
    }
    .await;
    let close = exchange.close().await.map_err(process_error);
    match result {
        Err(error) => Err(error),
        Ok(value) => {
            close?;
            Ok(value)
        }
    }
}

fn normalize(
    vendor: Vendor,
    value: &Value,
    captured_at: chrono::DateTime<chrono::Utc>,
) -> Result<SubscriptionUsage, AgentError> {
    let mut windows = Vec::new();
    collect_windows(value, None, &mut windows);
    if windows.is_empty() {
        return Err(AgentError::Protocol {
            code: -32010,
            message: "invalid usage response".into(),
        });
    }
    let limit_hit = windows.iter().any(|window| window.limit_hit);
    let next_reset_at = earliest_reset_at(&windows);
    Ok(SubscriptionUsage {
        vendor,
        plan_tier: None,
        status: if limit_hit {
            UsageStatus::LimitHit
        } else {
            UsageStatus::Available
        },
        limit_hit,
        next_reset_at,
        windows,
        credits: None,
        source: UsageSource::CliStdio,
        captured_at,
        error_code: None,
    })
}

pub(super) fn earliest_reset_at(windows: &[UsageWindow]) -> Option<String> {
    windows
        .iter()
        .filter_map(|window| window.resets_at.as_ref())
        .min_by(|a, b| reset_order(a).cmp(&reset_order(b)).then_with(|| a.cmp(b)))
        .cloned()
}

fn reset_order(value: &str) -> (u8, i64, u32) {
    if let Ok(seconds) = value.parse::<i64>() {
        return (0, seconds, 0);
    }
    if let Ok(timestamp) = chrono::DateTime::parse_from_rfc3339(value) {
        return (0, timestamp.timestamp(), timestamp.timestamp_subsec_nanos());
    }
    (1, 0, 0)
}

fn collect_windows(value: &Value, inferred_minutes: Option<u64>, windows: &mut Vec<UsageWindow>) {
    match value {
        Value::Array(values) => {
            for value in values {
                collect_windows(value, None, windows);
            }
        }
        Value::Object(map) => {
            let minutes = [
                "minutes",
                "windowDurationMins",
                "window_duration_mins",
                "windowMinutes",
            ]
            .iter()
            .find_map(|key| map.get(*key).and_then(Value::as_u64))
            .or(inferred_minutes);
            let utilization = [
                "utilization_pct",
                "utilizationPct",
                "utilization",
                "usedPercent",
                "used_percent",
            ]
            .iter()
            .find_map(|key| map.get(*key).and_then(Value::as_f64));
            if let (Some(minutes), Some(utilization_pct)) = (minutes, utilization) {
                let resets_at = ["resets_at", "resetsAt", "resetAt"]
                    .iter()
                    .find_map(|key| map.get(*key))
                    .and_then(|v| {
                        v.as_str()
                            .map(str::to_owned)
                            .or_else(|| v.as_i64().map(|n| n.to_string()))
                    });
                let limit_hit = map
                    .get("limitHit")
                    .or_else(|| map.get("limit_hit"))
                    .and_then(Value::as_bool)
                    .unwrap_or(utilization_pct >= 100.0);
                windows.push(UsageWindow {
                    kind: match minutes {
                        300 => UsageWindowKind::FiveHour,
                        10080 => UsageWindowKind::Weekly,
                        other => UsageWindowKind::Other(other),
                    },
                    minutes,
                    window_seconds: minutes.saturating_mul(60),
                    utilization_pct,
                    remaining_pct: (100.0 - utilization_pct).clamp(0.0, 100.0),
                    used: None,
                    limit: None,
                    resets_at,
                    limit_hit,
                });
            } else {
                for (key, value) in map {
                    let inferred = match key.as_str() {
                        "five_hour" | "fiveHour" => Some(300),
                        "seven_day" | "weekly" => Some(10080),
                        _ => None,
                    };
                    collect_windows(value, inferred, windows);
                }
            }
        }
        _ => {}
    }
}
