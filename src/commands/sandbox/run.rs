//! General command dispatch through a host isolation backend.
use super::{Invocation, Parsed, UsageError};
use crate::{cli::exit::ExitStatus, composition::Composition};
use noko_cliargs::{Scanner, Token};
use noko_procrun::{CommandSpec, StreamKind, SystemProcessRunner};
use noko_sandbox::{HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy};
use std::{
    collections::HashMap,
    future::Future,
    io::Write,
    path::PathBuf,
    pin::Pin,
    sync::Arc,
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

struct Run {
    backend: SandboxBackend,
    working: Option<PathBuf>,
    reads: Vec<PathBuf>,
    writes: Vec<PathBuf>,
    credentials: Vec<PathBuf>,
    env: Vec<String>,
    network: bool,
    timeout: u64,
    image: Option<String>,
    options: Option<String>,
    command: Vec<String>,
}

pub(super) fn parse(args: &[String]) -> Parsed {
    let mut run = Run {
        backend: SandboxBackend::Auto,
        working: None,
        reads: vec![],
        writes: vec![],
        credentials: vec![],
        env: vec![],
        network: false,
        timeout: 120_000,
        image: None,
        options: None,
        command: vec![],
    };
    let mut scanner = Scanner::new(args);
    let mut seen = std::collections::HashSet::new();
    while let Some(token) = scanner.next_token() {
        if token == Token::Terminator {
            run.command = scanner.rest();
            break;
        }
        let (name, attached) = match token {
            Token::LongFlag(n) => (n, None),
            Token::AttachedValue { flag, value } => (flag, Some(value)),
            Token::ShortFlag(flag) if flag == "h" => return Ok(Box::new(HelpOnly)),
            _ => {
                return Err(UsageError(
                    "sandbox run requires -- before the executable".into(),
                ));
            }
        };
        if name == "allow-network" && attached.is_none() {
            if !seen.insert(name) {
                return Err(UsageError("duplicate option".into()));
            }
            run.network = true;
            continue;
        }
        if matches!(name.as_str(), "help") && attached.is_none() {
            return Ok(Box::new(HelpOnly));
        }
        if !matches!(
            name.as_str(),
            "backend"
                | "working-dir"
                | "read-path"
                | "write-path"
                | "credential-path"
                | "env"
                | "timeout-ms"
                | "container-image"
                | "options"
        ) {
            return Err(UsageError(format!("unknown sandbox option: --{name}")));
        }
        if !matches!(
            name.as_str(),
            "read-path" | "write-path" | "credential-path" | "env"
        ) && !seen.insert(name.clone())
        {
            return Err(UsageError("duplicate option".into()));
        }
        let value = match attached {
            Some(v) if !v.is_empty() => v,
            Some(_) => return Err(UsageError("empty option value".into())),
            None => scanner
                .consume_value(true)
                .map_err(|e| UsageError(e.to_string()))?,
        };
        match name.as_str() {
            "backend" => {
                run.backend = match value.as_str() {
                    "auto" => SandboxBackend::Auto,
                    "seatbelt" => SandboxBackend::Seatbelt,
                    "bubblewrap" => SandboxBackend::Bubblewrap,
                    "container" => SandboxBackend::Container,
                    _ => return Err(UsageError("invalid sandbox backend".into())),
                }
            }
            "working-dir" => run.working = Some(value.into()),
            "read-path" => run.reads.push(value.into()),
            "write-path" => run.writes.push(value.into()),
            "credential-path" => run.credentials.push(value.into()),
            "env" if value.contains('=') => {
                return Err(UsageError("--env requires a variable name".into()));
            }
            "env" => run.env.push(value),
            "timeout-ms" => {
                run.timeout = value
                    .parse::<u64>()
                    .ok()
                    .filter(|n| *n > 0)
                    .ok_or_else(|| UsageError("invalid timeout".into()))?
            }
            "container-image" => run.image = Some(value),
            "options" => run.options = Some(value),
            _ => unreachable!(),
        }
    }
    if run.command.is_empty() {
        return Err(UsageError(
            "sandbox run requires an executable after --".into(),
        ));
    }
    Ok(Box::new(run))
}
const USAGE: &str = "Usage: noko sandbox run [--backend auto|seatbelt|bubblewrap|container] [--working-dir PATH] [--read-path PATH]... [--write-path PATH]... [--credential-path PATH]... [--env NAME]... [--allow-network] [--timeout-ms N] [--container-image IMAGE] [--options TEXT] -- <executable> [arguments...]";

struct HelpOnly;
impl Invocation for HelpOnly {
    fn execute<'a>(
        self: Box<Self>,
        _ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            println!("{USAGE}");
            ExitStatus::child(0)
        })
    }
}

impl Invocation for Run {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            match self.execute_run(ctx, cancel).await {
                Ok(code) => ExitStatus::child(code),
                Err(e) => {
                    eprintln!("sandbox error: {e}");
                    ExitStatus::ContainerGuard
                }
            }
        })
    }
}
impl Run {
    async fn execute_run(
        self,
        ctx: &Composition,
        cancel: CancellationToken,
    ) -> Result<i32, String> {
        if let Some(options) = &self.options {
            let value: serde_json::Value = serde_json::from_str(options)
                .map_err(|e| format!("invalid sandbox options: {e}"))?;
            if value != serde_json::json!({}) {
                return Err("sandbox options are not supported by this backend".into());
            }
        }
        if self.backend == SandboxBackend::Container || self.image.is_some() {
            return Err("container sandbox run is unavailable".into());
        }
        let backend = match self.backend {
            SandboxBackend::Auto if cfg!(target_os = "macos") => SandboxBackend::Seatbelt,
            SandboxBackend::Auto if cfg!(target_os = "linux") => SandboxBackend::Bubblewrap,
            SandboxBackend::Auto => return Err("no sandbox backend on this platform".into()),
            other => other,
        };
        let working = self
            .working
            .unwrap_or_else(|| ctx.cwd.clone())
            .canonicalize()
            .map_err(|e| e.to_string())?;
        let program = PathBuf::from(&self.command[0]);
        let program = if program.is_absolute() {
            program
        } else if program.components().count() > 1 {
            working.join(program)
        } else {
            ctx.env
                .get("PATH")
                .and_then(|path| {
                    std::env::split_paths(path)
                        .map(|dir| dir.join(&program))
                        .find(|p| p.is_file())
                })
                .ok_or("executable unavailable")?
        };
        let program = program.canonicalize().map_err(|e| e.to_string())?;
        noko_fsafe::ensure_private_dir(&ctx.app_root, &Default::default())
            .map_err(|e| e.to_string())?;
        let state = tempfile::Builder::new()
            .prefix("sandbox-run-")
            .tempdir_in(&ctx.app_root)
            .map_err(|e| e.to_string())?;
        let env: HashMap<_, _> = self
            .env
            .iter()
            .filter_map(|key| ctx.env.get(key).map(|v| (key.clone(), v.clone())))
            .collect();
        let policy = SandboxPolicy {
            backend,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: if self.network {
                NetworkPolicy::EgressAllowed
            } else {
                NetworkPolicy::Denied
            },
            working_dir: working,
            read_paths: self.reads,
            write_paths: self.writes,
            deny_write_paths: vec![],
            credential_paths: self.credentials,
            environment: env,
        };
        let host = HostPaths {
            app_root: ctx.app_root.clone(),
            owner_home: ctx.home.clone(),
            state_dir: state.path().to_owned(),
        };
        let mut command = CommandSpec::new(program);
        command.args = self.command[1..].to_vec();
        command.inherit_env = false;
        command.deadline = SystemTime::now()
            .checked_add(Duration::from_millis(self.timeout))
            .map(Into::into);
        command.on_chunk = Some(Arc::new(|kind, bytes| match kind {
            StreamKind::Stdout => {
                let _ = std::io::stdout().write_all(bytes);
                let _ = std::io::stdout().flush();
            }
            StreamKind::Stderr => {
                let _ = std::io::stderr().write_all(bytes);
                let _ = std::io::stderr().flush();
            }
        }));
        let result = match backend {
            SandboxBackend::Seatbelt => noko_sandbox::run_seatbelt_explicit_writes(
                &policy,
                &host,
                command,
                &SystemProcessRunner,
                cancel,
            )
            .await
            .map_err(|e| e.to_string()),
            SandboxBackend::Bubblewrap => noko_sandbox::run_bubblewrap_explicit_writes(
                &policy,
                &host,
                command,
                &SystemProcessRunner,
                cancel,
            )
            .await
            .map_err(|e| e.to_string()),
            _ => Err("sandbox backend unavailable".into()),
        }?;
        Ok(result.exit_code)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn help_before_separator_is_accepted_not_unknown_option() {
        assert!(parse(&args(&["--help"])).is_ok());
        assert!(parse(&args(&["-h"])).is_ok());
        assert!(parse(&args(&["--backend", "auto", "--help"])).is_ok());
    }

    #[test]
    fn unknown_option_is_still_refused() {
        assert!(parse(&args(&["--bogus", "--", "true"])).is_err());
    }
}
