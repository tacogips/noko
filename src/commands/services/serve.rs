//! Serve command and one-shot probes.
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    commands::{Invocation, Parsed, UsageError},
    composition::{
        Composition,
        serve::{self, ServeOptions},
    },
};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

enum Command {
    Host(Box<ServeOptions>),
    Probe(String),
    Help(String),
}

pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    let mut options = ServeOptions::default();
    if argv
        .iter()
        .any(|arg| arg == "--before-snapshot" || arg.starts_with("--before-snapshot="))
    {
        return Err(UsageError("--before-snapshot pages workflow snapshot history; use noko workflow versions --before-snapshot".into()));
    }
    if let Some(first) = argv.first().filter(|s| !s.starts_with('-')) {
        if !matches!(first.as_str(), "status" | "health" | "overview" | "graphql") {
            return Err(UsageError(format!("unknown serve command: {first}")));
        }
        if argv.len() == 2 && matches!(argv[1].as_str(), "--help" | "-h") {
            return Ok(Box::new(Command::Help(first.clone())));
        }
        if argv.len() != 1 {
            return Err(UsageError("unexpected probe arguments".into()));
        }
        return Ok(Box::new(Command::Probe(first.clone())));
    }
    let mut i = 0;
    while i < argv.len() {
        let arg = &argv[i];
        if matches!(arg.as_str(), "--help" | "-h") {
            return Ok(Box::new(Command::Help(String::new())));
        }
        let (flag, attached) = arg
            .split_once('=')
            .map_or((arg.as_str(), None), |(a, b)| (a, Some(b)));
        if !matches!(
            flag,
            "--profile"
                | "--host"
                | "--port"
                | "--server-name"
                | "--web-root"
                | "--working-dir"
                | "--monitor-poll-ms"
                | "--monitor-reattach-backoff-ms"
                | "--monitor-ownership-retry-ms"
        ) {
            return Err(UsageError(format!("unknown option: {flag}")));
        }
        let value = if let Some(v) = attached {
            v
        } else {
            i += 1;
            argv.get(i)
                .map(String::as_str)
                .ok_or_else(|| UsageError(format!("missing value for {flag}")))?
        };
        if value.is_empty() || value.starts_with("--") {
            return Err(UsageError(format!("missing value for {flag}")));
        }
        match flag {
            "--profile" => {
                if !crate::composition::instances::profile::validate(value) {
                    return Err(UsageError("invalid profile".into()));
                }
                options.profile = value.into();
            }
            "--host" => options.host = value.into(),
            "--port" => {
                options.port = value
                    .parse()
                    .map_err(|_| UsageError("invalid port".into()))?
            }
            "--server-name" => options.server_name = Some(value.into()),
            "--web-root" => options.web_root = Some(value.into()),
            "--working-dir" => options.working_dir = Some(value.into()),
            "--monitor-poll-ms"
            | "--monitor-reattach-backoff-ms"
            | "--monitor-ownership-retry-ms" => {
                let millis = value
                    .parse::<u64>()
                    .ok()
                    .filter(|n| *n > 0)
                    .ok_or_else(|| UsageError(format!("{flag} must be a positive integer")))?;
                let duration = std::time::Duration::from_millis(millis);
                match flag {
                    "--monitor-poll-ms" => options.monitor_timings.poll = duration,
                    "--monitor-reattach-backoff-ms" => {
                        options.monitor_timings.reattach_backoff = duration
                    }
                    "--monitor-ownership-retry-ms" => {
                        options.monitor_timings.ownership_retry = duration
                    }
                    _ => unreachable!(),
                }
            }
            _ => unreachable!(),
        }
        i += 1;
    }
    Ok(Box::new(Command::Host(Box::new(options))))
}
pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko serve [--profile NAME] [--host HOST] [--port PORT] [--server-name NAME] [--web-root DIR] [--working-dir DIR] [--monitor-poll-ms N] [--monitor-reattach-backoff-ms N] [--monitor-ownership-retry-ms N]\n       noko serve {status|health|overview|graphql}\n\nEnabled topic autonomous pools are validated then rejected with AUTONOMY_NOT_AVAILABLE.\nA host-enabled pool with no enabled topics does not prevent startup.\n--topic launches are rejected with TOPIC_POOL_NOT_ENABLED in this release."
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let result = match *self {
                Self::Help(ref operation) => {
                    if operation.is_empty() {
                        println!("{}", help(TopLevel::Serve));
                    } else {
                        let description = match operation.as_str() {
                            "status" | "health" => "Probe the running server's health endpoint.",
                            "overview" => "Request the running server's overview.",
                            "graphql" => "Probe the running server's GraphQL endpoint.",
                            _ => unreachable!(),
                        };
                        println!("Usage: noko serve {operation}\n\n{description}");
                    }
                    return ExitStatus::Success;
                }
                Self::Host(options) => serve::run(ctx, *options, cancel).await,
                Self::Probe(operation) => serve::probe(ctx, &operation).await,
            };
            match result {
                Ok(()) => ExitStatus::Success,
                Err(error) => {
                    eprintln!("{error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn monitor_timing_options_require_positive_integers() {
        for flag in [
            "--monitor-poll-ms",
            "--monitor-reattach-backoff-ms",
            "--monitor-ownership-retry-ms",
        ] {
            assert!(parse(TopLevel::Serve, &[flag.into(), "12".into()]).is_ok());
            assert!(parse(TopLevel::Serve, &[flag.into(), "0".into()]).is_err());
            assert!(parse(TopLevel::Serve, &[flag.into(), "invalid".into()]).is_err());
        }
    }

    #[test]
    fn rejects_removed_session_store_flag() {
        assert!(parse(TopLevel::Serve, &["--session-store".into(), "/tmp".into()]).is_err());
    }
}
