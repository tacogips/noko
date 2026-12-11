//! Vendor hook input and capture.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use noko_hook::{Capture, HookError, Input, Outcome, Sink, Vendor};
use std::{future::Future, path::PathBuf, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Hook {
    vendor: Vendor,
    file: Option<PathBuf>,
    dry_run: bool,
}

struct ReportingSink<'a> {
    inner: &'a mut dyn Sink,
    records: Vec<String>,
}

fn vendor_name(vendor: Vendor) -> &'static str {
    match vendor {
        Vendor::Codex => "codex",
        Vendor::Claude => "claude",
        Vendor::Cursor => "cursor",
        Vendor::Gemini => "gemini",
    }
}

impl Sink for ReportingSink<'_> {
    fn record(&mut self, capture: Capture) -> Result<(), HookError> {
        let vendor = vendor_name(capture.vendor);
        let records = vec![
            format!("vendor={vendor}"),
            format!("event={}", capture.event),
            format!("agentSessionId={}", capture.session_id),
        ];
        self.inner.record(capture)?;
        self.records = records;
        Ok(())
    }
}

pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let vendor = match scanner.next_token() {
        Some(Token::Positional(name)) => name
            .parse()
            .map_err(|_| UsageError(format!("unknown hook vendor: {name}")))?,
        _ => {
            return Err(UsageError(
                "expected hook vendor: codex, claude, cursor, or gemini".into(),
            ));
        }
    };
    let mut file = None;
    let mut dry_run = false;
    while let Some(token) = scanner.next_token() {
        match token {
            Token::LongFlag(flag) if flag == "dry-run" && !dry_run => dry_run = true,
            Token::Positional(path) if file.is_none() => file = Some(PathBuf::from(path)),
            _ => return Err(UsageError("invalid hook arguments".into())),
        }
    }
    if dry_run && file.is_some() {
        return Err(UsageError(
            "--dry-run cannot be combined with a file".into(),
        ));
    }
    Ok(Box::new(Hook {
        vendor,
        file,
        dry_run,
    }))
}

impl Invocation for Hook {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let payload = if self.dry_run {
                noko_hook::read_payload(Input::DryRun)
            } else if let Some(path) = &self.file {
                match std::fs::File::open(path) {
                    Ok(mut file) => noko_hook::read_payload(Input::File(&mut file)),
                    Err(_) => Err(HookError::Input),
                }
            } else {
                noko_hook::read_payload(Input::Stdin(&mut std::io::stdin().lock()))
            };
            let result = payload.and_then(|payload| {
                let mut redactor = noko_redact::Redactor::new();
                redactor.register_env_values(
                    ctx.env
                        .iter()
                        .filter(|(key, _)| {
                            let key = key.to_ascii_lowercase();
                            [
                                "token",
                                "secret",
                                "password",
                                "credential",
                                "api_key",
                                "apikey",
                            ]
                            .iter()
                            .any(|part| key.contains(part))
                        })
                        .map(|(_, value)| value.clone()),
                );
                let vendor = vendor_name(self.vendor);
                let mut inner = ctx.hook_sink();
                let mut sink = ReportingSink {
                    inner: &mut inner,
                    records: Vec::new(),
                };
                let result =
                    noko_hook::capture(self.vendor, payload, &ctx.env, &redactor, &mut sink)?;
                let target = match &self.file {
                    Some(path) => redactor.redact_str(&path.to_string_lossy()),
                    None if self.dry_run => "dry-run".to_owned(),
                    None => "stdin".to_owned(),
                };
                let status = match result {
                    Outcome::Recorded => "ok",
                    Outcome::Skipped => "skipped",
                };
                Ok(serde_json::json!({
                    "command": vendor,
                    "records": sink.records,
                    "scope": "hook",
                    "status": status,
                    "target": target,
                }))
            });
            match result {
                Ok(value) => {
                    println!("{value}");
                    ExitStatus::Success
                }
                Err(error) => {
                    eprintln!("{error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko hook <codex|claude|cursor|gemini> [--dry-run | FILE]"
}
