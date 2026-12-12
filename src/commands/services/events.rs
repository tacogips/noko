//! Event source command-line operations.
mod operations;
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use std::{collections::BTreeMap, future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Command {
    op: String,
    identity: Option<String>,
    options: BTreeMap<String, String>,
    flags: Vec<String>,
    help: bool,
}

pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut positional = Vec::new();
    let mut options = BTreeMap::new();
    let mut flags = Vec::new();
    let mut help = false;
    while let Some(token) = scanner.next_token() {
        let (name, value) = match token {
            Token::Positional(v) => {
                positional.push(v);
                continue;
            }
            Token::LongFlag(name) if name == "help" => {
                help = true;
                continue;
            }
            Token::LongFlag(name) if matches!(name.as_str(), "read-only" | "dry-run") => {
                flags.push(name);
                continue;
            }
            Token::LongFlag(name) => {
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                (name, value)
            }
            Token::AttachedValue { flag, value } if !value.is_empty() => (flag, value),
            _ => return Err(UsageError("invalid option".into())),
        };
        if !matches!(
            name.as_str(),
            "scope"
                | "output"
                | "event-file"
                | "file"
                | "mock-scenario"
                | "status"
                | "limit"
                | "runtime-environment-channel"
        ) {
            return Err(UsageError(format!("unknown option --{name}")));
        }
        if name == "limit"
            && value
                .parse::<u32>()
                .ok()
                .is_none_or(|v| !(1..=1000).contains(&v))
        {
            return Err(UsageError("--limit must be between 1 and 1000".into()));
        }
        if name == "output" && !matches!(value.as_str(), "json" | "jsonl" | "text" | "table") {
            return Err(UsageError("invalid output format".into()));
        }
        if name == "scope" && !matches!(value.as_str(), "project" | "user" | "all" | "auto") {
            return Err(UsageError("invalid scope".into()));
        }
        if name == "status" && !matches!(value.as_str(), "dispatched" | "skipped" | "failed") {
            return Err(UsageError("invalid event status".into()));
        }
        if options.insert(name.clone(), value).is_some() {
            return Err(UsageError(format!("duplicate option --{name}")));
        }
    }
    let mut op = positional.first().cloned().unwrap_or_default();
    let mut index = 1;
    if op == "schedules" {
        op = format!("schedules {}", positional.get(1).map_or("", String::as_str));
        index = 2;
    }
    if !help
        && !matches!(
            op.as_str(),
            "validate"
                | "emit"
                | "list"
                | "replay"
                | "serve"
                | "replies"
                | "schedules list"
                | "schedules inspect"
                | "schedules cancel"
        )
    {
        return Err(UsageError("unknown events operation".into()));
    }
    let needs_id = matches!(
        op.as_str(),
        "emit" | "replay" | "schedules inspect" | "schedules cancel"
    );
    if !help && (positional.len() != index + usize::from(needs_id)) {
        return Err(UsageError("invalid event command arguments".into()));
    }
    Ok(Box::new(Command {
        op,
        identity: positional.get(index).cloned(),
        options,
        flags,
        help,
    }))
}
pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko events {validate|emit|list|replay|serve|replies|schedules} [options]\n  --scope --output --event-file --file --mock-scenario --dry-run --status --limit --read-only --runtime-environment-channel\n  serve --limit counts processed events, including suppressed events."
}
impl Command {
    fn option(&self, key: &str) -> Option<&str> {
        self.options.get(key).map(String::as_str)
    }
    fn flag(&self, key: &str) -> bool {
        self.flags.iter().any(|f| f == key)
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.help {
                println!("{}", help(TopLevel::Events));
                return ExitStatus::Success;
            }
            match operations::run(&self, ctx, cancel).await {
                Ok((mut value, success)) => {
                    value.sort_all_objects();
                    if self.option("output") == Some("jsonl") && value.is_array() {
                        for item in value.as_array().into_iter().flatten() {
                            println!("{item}");
                        }
                    } else if self.op == "list" && self.option("output") == Some("json") {
                        println!("{}", serde_json::json!({"events": value}));
                    } else if self.op == "schedules list" && self.option("output") == Some("json") {
                        println!("{}", serde_json::json!({"schedules": value}));
                    } else if self.op == "replies" && self.option("output") == Some("json") {
                        println!("{}", serde_json::json!({"replies": value}));
                    } else {
                        println!("{value}");
                    }
                    if success {
                        ExitStatus::Success
                    } else {
                        ExitStatus::Failure
                    }
                }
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
    fn rejects_removed_d39_path_flags() {
        for flag in [
            "--session-store",
            "--artifact-root",
            "--workflow-definition-dir",
            "--event-root",
            "--runtime-environment-file",
        ] {
            let err = parse(
                TopLevel::Events,
                &["list".into(), flag.into(), "/tmp".into()],
            );
            assert!(err.is_err(), "expected {flag} to be rejected");
        }
    }
}
