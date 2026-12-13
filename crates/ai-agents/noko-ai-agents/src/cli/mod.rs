//! Embeddable command-line interface.
mod client;
#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub use client::formal_hooks;
mod commands;
mod openrouter_decisions;
mod server;
mod typesafe;
use crate::{
    core::{EnvMap, Vendor},
    driver::{
        acp_external::{AcpBackend, ConfinedAcpExecutor},
        dispatch::MultiVendorExecutor,
        httpturn::{HttpxTransport, StreamingHttpTransport},
        pi_rpc::ConfinedPiExecutor,
    },
    executor::{
        DefaultReadinessChecker, Executor, ReadinessChecker, ReadinessParams, ReadinessStatus,
    },
};
use noko_cliargs::{Scanner, Token};
use noko_clock::{Clock, SystemClock};
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio_util::sync::CancellationToken;

pub struct CliIo {
    pub stdin: Box<dyn AsyncRead + Send + Unpin>,
    pub stdout: Box<dyn AsyncWrite + Send + Unpin>,
    pub stderr: Box<dyn AsyncWrite + Send + Unpin>,
}

const PI_RPC_WORKING_DIR: &str = "NOKO_PI_RPC_WORKING_DIR";
const MUSE_ACP_WORKING_DIR: &str = "NOKO_MUSE_ACP_WORKING_DIR";
const OPENCODE_ACP_WORKING_DIR: &str = "NOKO_OPENCODE_ACP_WORKING_DIR";
const KIRO_ACP_WORKING_DIR: &str = "NOKO_KIRO_ACP_WORKING_DIR";
const CURSOR_ACP_WORKING_DIR: &str = "NOKO_CURSOR_ACP_WORKING_DIR";

pub async fn run(args: Vec<String>, env: EnvMap, io: CliIo, cancel: CancellationToken) -> i32 {
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let transport: Arc<dyn StreamingHttpTransport> = Arc::new(HttpxTransport::new());
    // These process-level settings are trusted host configuration. The launcher
    // must itself enforce filesystem and network confinement before invoking ACP.
    let mut executor = MultiVendorExecutor::new(transport.clone(), clock.clone());
    match (
        env.get("NOKO_CURSOR_ACP_CONFINED_LAUNCHER"),
        env.get(CURSOR_ACP_WORKING_DIR),
    ) {
        (None, None) => {}
        (Some(launcher), Some(cwd)) => {
            match ConfinedAcpExecutor::new(
                AcpBackend::Cursor,
                launcher.into(),
                cwd.into(),
                clock.clone(),
            ) {
                Ok(cursor) => executor = executor.with_cursor_acp_launcher(cursor),
                Err(_) => {
                    let mut stderr = io.stderr;
                    let _ = stderr
                        .write_all(b"UsageError: invalid trusted Cursor ACP configuration\n")
                        .await;
                    return 2;
                }
            }
        }
        _ => {
            let mut stderr = io.stderr;
            let _ = stderr
                .write_all(b"UsageError: incomplete trusted Cursor ACP configuration\n")
                .await;
            return 2;
        }
    }
    match (
        env.get("NOKO_KIRO_ACP_CONFINED_LAUNCHER"),
        env.get(KIRO_ACP_WORKING_DIR),
    ) {
        (None, None) => {}
        (Some(launcher), Some(cwd)) => {
            match ConfinedAcpExecutor::new(
                AcpBackend::Kiro,
                launcher.into(),
                cwd.into(),
                clock.clone(),
            ) {
                Ok(kiro) => executor = executor.with_kiro_acp_launcher(kiro),
                Err(_) => {
                    let mut stderr = io.stderr;
                    let _ = stderr
                        .write_all(b"UsageError: invalid trusted Kiro ACP configuration\n")
                        .await;
                    return 2;
                }
            }
        }
        _ => {
            let mut stderr = io.stderr;
            let _ = stderr
                .write_all(b"UsageError: incomplete trusted Kiro ACP configuration\n")
                .await;
            return 2;
        }
    }
    match (
        env.get("NOKO_OPENCODE_ACP_CONFINED_LAUNCHER"),
        env.get(OPENCODE_ACP_WORKING_DIR),
    ) {
        (None, None) => {}
        (Some(launcher), Some(cwd)) => match ConfinedAcpExecutor::new(
            AcpBackend::OpenCode,
            launcher.into(),
            cwd.into(),
            clock.clone(),
        ) {
            // The standalone CLI has no catalog grant, so it permits only the
            // OpenCode default placeholder model. Hosts may grant explicit models.
            Ok(opencode) => executor = executor.with_opencode_acp_launcher(opencode),
            Err(_) => {
                let mut stderr = io.stderr;
                let _ = stderr
                    .write_all(b"UsageError: invalid trusted OpenCode ACP configuration\n")
                    .await;
                return 2;
            }
        },
        _ => {
            let mut stderr = io.stderr;
            let _ = stderr
                .write_all(b"UsageError: incomplete trusted OpenCode ACP configuration\n")
                .await;
            return 2;
        }
    }
    match (
        env.get("NOKO_MUSE_ACP_CONFINED_LAUNCHER"),
        env.get(MUSE_ACP_WORKING_DIR),
    ) {
        (None, None) => {}
        (Some(launcher), Some(cwd)) => match ConfinedAcpExecutor::new(
            AcpBackend::Muse,
            launcher.into(),
            cwd.into(),
            clock.clone(),
        ) {
            Ok(muse) => executor = executor.with_muse_acp_launcher(muse),
            Err(_) => {
                let mut stderr = io.stderr;
                let _ = stderr
                    .write_all(b"UsageError: invalid trusted Muse ACP configuration\n")
                    .await;
                return 2;
            }
        },
        _ => {
            let mut stderr = io.stderr;
            let _ = stderr
                .write_all(b"UsageError: incomplete trusted Muse ACP configuration\n")
                .await;
            return 2;
        }
    }
    match (
        env.get("NOKO_PI_RPC_CONFINED_LAUNCHER"),
        env.get(PI_RPC_WORKING_DIR),
    ) {
        (None, None) => {}
        (Some(launcher), Some(cwd)) => {
            match ConfinedPiExecutor::new(launcher.into(), cwd.into(), clock.clone()) {
                Ok(pi) => executor = executor.with_pi_rpc_launcher(pi),
                Err(_) => {
                    let mut stderr = io.stderr;
                    let _ = stderr
                        .write_all(b"UsageError: invalid trusted pi RPC configuration\n")
                        .await;
                    return 2;
                }
            }
        }
        _ => {
            let mut stderr = io.stderr;
            let _ = stderr
                .write_all(b"UsageError: incomplete trusted pi RPC configuration\n")
                .await;
            return 2;
        }
    }
    let executor = Arc::new(executor);
    run_with_executor(args, env, io, cancel, executor, transport, clock).await
}

pub async fn run_with_executor(
    args: Vec<String>,
    env: EnvMap,
    mut io: CliIo,
    cancel: CancellationToken,
    executor: Arc<dyn Executor>,
    transport: Arc<dyn StreamingHttpTransport>,
    clock: Arc<dyn Clock>,
) -> i32 {
    let mut scanner = Scanner::new(&args);
    let mut command = None;
    let mut vendor = None;
    let mut permissions = false;
    let mut agent = false;
    while let Some(token) = scanner.next_token() {
        match token {
            Token::LongFlag(name) if name == "help" => {
                let _ = io.stdout.write_all(b"Usage: noko-ai-agents <server|client|readiness|models|subscription-usage|transcribe|decide> [options]\n").await;
                return 0;
            }
            Token::ShortFlag(name) if name == "h" => {
                let _ = io.stdout.write_all(b"Usage: noko-ai-agents <server|client|readiness|models|subscription-usage|transcribe|decide> [options]\n").await;
                return 0;
            }
            Token::LongFlag(name) if name == "version" => {
                let _ = io
                    .stdout
                    .write_all(
                        format!("{}\n", noko_buildinfo::format_version("noko-ai-agents"))
                            .as_bytes(),
                    )
                    .await;
                return 0;
            }
            Token::Positional(value) if command.is_none() => command = Some(value),
            Token::LongFlag(name)
                if name == "vendor" || name == "permissions" || name == "agent" =>
            {
                let Ok(value) = scanner.consume_value(true) else {
                    let _ = io
                        .stderr
                        .write_all(b"UsageError: missing or invalid option value\n")
                        .await;
                    return 2;
                };
                match name.as_str() {
                    "vendor" => vendor = Some(value),
                    "permissions" => permissions = true,
                    _ => agent = true,
                }
            }
            Token::AttachedValue { flag, value }
                if flag == "vendor" || flag == "permissions" || flag == "agent" =>
            {
                if value.is_empty() || value.starts_with('-') {
                    let _ = io
                        .stderr
                        .write_all(b"UsageError: missing or invalid option value\n")
                        .await;
                    return 2;
                }
                match flag.as_str() {
                    "vendor" => vendor = Some(value),
                    "permissions" => permissions = true,
                    _ => agent = true,
                }
            }
            Token::Terminator => {
                let _ = scanner.rest();
                break;
            }
            _ => {}
        }
    }
    if permissions && agent {
        let _ = io
            .stderr
            .write_all(b"UsageError: --permissions cannot be combined with --agent\n")
            .await;
        return 2;
    }
    if let Some(name @ ("models" | "subscription-usage" | "transcribe" | "decide")) =
        command.as_deref()
    {
        return commands::run(name, &args, env, io, cancel, transport, clock).await;
    }
    if command.as_deref() == Some("server") {
        let vendor = match vendor.as_deref().unwrap_or("claude-code").parse::<Vendor>() {
            Ok(v) => v,
            Err(e) => {
                let _ = io
                    .stderr
                    .write_all(format!("UsageError: {e}\n").as_bytes())
                    .await;
                return 2;
            }
        };
        return server::run(env, io, cancel, executor, clock, vendor).await;
    }
    if command.as_deref() == Some("client") {
        return client::run(&args, env, io, cancel, executor, clock).await;
    }
    if command.as_deref() == Some("readiness") {
        let Some(vendor) = vendor.and_then(|s| s.parse::<Vendor>().ok()) else {
            let _ = io
                .stderr
                .write_all(b"UsageError: valid --vendor is required\n")
                .await;
            return 2;
        };
        let status = DefaultReadinessChecker.readiness(&ReadinessParams {
            vendor,
            protocol_version: "1.0".into(),
            executable: None,
            api_key_env: None,
            env,
        });
        let ready = status == ReadinessStatus::Ready;
        let _ = io
            .stdout
            .write_all(if ready { b"ready\n" } else { b"unavailable\n" })
            .await;
        return i32::from(!ready);
    }
    let _ = io
        .stderr
        .write_all(b"UsageError: command is not available\n")
        .await;
    2
}
