//! Maintenance commands and catalog-backed command help.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use noko_surface::Binding;
use std::{collections::BTreeMap, future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

mod cache;
mod doctor;
mod gc;
mod memory;
mod storage;

struct Command {
    top: TopLevel,
    operation: String,
    positional: Vec<String>,
    options: BTreeMap<String, Vec<String>>,
    help: bool,
}

pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut tokens = Vec::new();
    while let Some(token) = scanner.next_token() {
        tokens.push(token);
    }
    if matches!(top, TopLevel::Memory | TopLevel::Cache | TopLevel::Storage)
        && (argv.is_empty() || matches!(argv.first().map(String::as_str), Some("--help" | "-h")))
    {
        return Ok(Box::new(Command {
            top,
            operation: String::new(),
            positional: Vec::new(),
            options: BTreeMap::new(),
            help: true,
        }));
    }
    let mut index = 0;
    let operation = if matches!(top, TopLevel::Memory | TopLevel::Cache | TopLevel::Storage) {
        match tokens.first() {
            Some(Token::Positional(value)) => {
                index = 1;
                value.clone()
            }
            _ => return Err(UsageError(help(top).into())),
        }
    } else if top == TopLevel::Doctor
        && matches!(tokens.first(), Some(Token::Positional(value)) if value == "storage")
    {
        index = 1;
        "storage".into()
    } else {
        String::new()
    };
    let path = if operation.is_empty() {
        format!("noko {}", top.name())
    } else {
        format!("noko {} {operation}", top.name())
    };
    let binding = noko_surface::catalog()
        .iter()
        .flat_map(|op| op.bindings)
        .find_map(|binding| match binding {
            Binding::Cli {
                path: candidate,
                options,
            } if *candidate == path => Some(*options),
            _ => None,
        })
        .ok_or_else(|| UsageError(help(top).into()))?;
    let mut positional = Vec::new();
    let mut options: BTreeMap<String, Vec<String>> = BTreeMap::new();
    let mut wants_help = false;
    while index < tokens.len() {
        match &tokens[index] {
            Token::Positional(value) => positional.push(value.clone()),
            Token::LongFlag(name) if name == "help" => wants_help = true,
            Token::ShortFlag(name) if name == "h" => wants_help = true,
            Token::LongFlag(name) => {
                if !binding.contains(&format!("--{name}").as_str()) {
                    return Err(UsageError(format!("unknown option: --{name}")));
                }
                let flag = matches!(
                    noko_surface::cli_option_arity(&path, &format!("--{name}")),
                    Some(noko_surface::CliOptionArity::Boolean)
                );
                let value = if flag {
                    String::new()
                } else {
                    index += 1;
                    match tokens.get(index) {
                        Some(Token::Positional(value)) => value.clone(),
                        _ => return Err(UsageError(format!("missing value for --{name}"))),
                    }
                };
                options.entry(name.clone()).or_default().push(value);
            }
            Token::AttachedValue { flag, value } => {
                if !binding.contains(&format!("--{flag}").as_str())
                    || value.is_empty()
                    || matches!(
                        noko_surface::cli_option_arity(&path, &format!("--{flag}")),
                        Some(noko_surface::CliOptionArity::Boolean)
                    )
                {
                    return Err(UsageError(format!("invalid option: --{flag}")));
                }
                options.entry(flag.clone()).or_default().push(value.clone());
            }
            _ => return Err(UsageError(help(top).into())),
        }
        index += 1;
    }
    let command = Command {
        top,
        operation,
        positional,
        options,
        help: wants_help,
    };
    if !wants_help
        && !matches!(top, TopLevel::Doctor | TopLevel::Storage | TopLevel::Gc)
        && command.value("output") == Some("text")
    {
        return Err(UsageError(
            "--output text is not supported for this command".into(),
        ));
    }
    if top == TopLevel::Storage && !wants_help {
        storage::validate(&command)?;
    }
    Ok(Box::new(command))
}

pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Memory => {
            "Usage: noko memory {save|update|load|search|metadata|tags|related-ids|history|show-version|restore-version|retire-history|undo|redo} [arguments]"
        }
        TopLevel::Cache => {
            "Usage: noko cache {configure|put|get|keys|protect|reconcile|maintain|delete|prune} [arguments]"
        }
        TopLevel::Doctor => {
            "Usage: noko doctor [storage] [--scope SCOPE] [--working-dir PATH] [--top N] [--output text|json]"
        }
        TopLevel::Storage => "Usage: noko storage {compact|container} [arguments]",
        TopLevel::Gc => {
            "Usage: noko gc [--scope user|project|all] [--dry-run] [arguments]\n  \
             Operates on the configured database and artifact root from config.toml.\n  \
             Artifact directories that the store does not own are kept and listed in\n  \
             targets[].skippedArtifacts; their cleanup stays pending."
        }
        _ => unreachable!("incorrect command module"),
    }
}
impl Command {
    fn value(&self, key: &str) -> Option<&str> {
        self.options
            .get(key)
            .and_then(|v| v.last())
            .map(String::as_str)
    }
    fn print_help(&self) {
        if matches!(self.top, TopLevel::Gc)
            || (self.operation.is_empty()
                && matches!(
                    self.top,
                    TopLevel::Memory | TopLevel::Cache | TopLevel::Storage
                ))
        {
            println!("{}", help(self.top));
            return;
        }
        let path = format!("noko {} {}", self.top.name(), self.operation);
        if let Some((name, opts)) = noko_surface::catalog()
            .iter()
            .flat_map(|op| op.bindings)
            .find_map(|binding| match binding {
                Binding::Cli {
                    path: name,
                    options,
                } if *name == path.trim_end() => Some((*name, *options)),
                _ => None,
            })
        {
            println!("Usage: {name} [arguments]\nOptions: {}", opts.join(" "));
        }
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.help {
                self.print_help();
                return ExitStatus::Success;
            }
            let result = match self.top {
                TopLevel::Doctor => doctor::run(&self, ctx),
                TopLevel::Memory => memory::run(&self, ctx),
                TopLevel::Cache => cache::run(&self, ctx),
                TopLevel::Gc => gc::run(&self, ctx),
                TopLevel::Storage => storage::run(&self, ctx, _cancel).await,
                _ => Err(format!(
                    "{} {} is not available in this build",
                    self.top.name(),
                    self.operation
                )),
            };
            match result {
                Ok(()) => ExitStatus::Success,
                Err(error) if error == "storage: low" => ExitStatus::child(3),
                Err(error) => {
                    if let Some(message) = error.strip_prefix("runtime: ") {
                        eprintln!("{message}");
                        ExitStatus::Failure
                    } else {
                        eprintln!("{error}");
                        ExitStatus::Usage
                    }
                }
            }
        })
    }
}

fn runtime_error(error: impl std::fmt::Display) -> String {
    format!("runtime: {error}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_fsafe::{PrivateDirOptions, ensure_private_dir, write_private};

    #[test]
    fn gc_and_storage_compact_reject_session_store_flag() {
        assert!(parse(TopLevel::Gc, &["--session-store".into(), "/tmp".into()]).is_err());
        assert!(
            parse(
                TopLevel::Storage,
                &["compact".into(), "--session-store".into(), "/tmp".into()]
            )
            .is_err()
        );
    }

    #[tokio::test]
    async fn gc_dry_run_inspects_configured_database_without_session_store() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let xdg = root.join("xdg");
        let work = root.join("work");
        std::fs::create_dir_all(&work).unwrap();
        let db_path = root.join("custom-db/my-noko.sqlite");
        ensure_private_dir(db_path.parent().unwrap(), &PrivateDirOptions::default()).unwrap();
        let _db = noko_store_sqlite::schema::open_db_file(&db_path).unwrap();
        let config_path = xdg.join("noko/config.toml");
        ensure_private_dir(config_path.parent().unwrap(), &PrivateDirOptions::default()).unwrap();
        let toml = format!(
            "[paths]\ndatabase = {}\n",
            toml::Value::String(db_path.display().to_string())
        );
        write_private(&config_path, toml.as_bytes()).unwrap();

        let mut env = noko_sandbox::EnvMap::new();
        env.insert("XDG_CONFIG_HOME".into(), xdg.display().to_string());
        let ctx = Composition::from_parts(
            Default::default(),
            env,
            root.clone(),
            work.clone(),
            root.join("app"),
            root.join("noko"),
        );

        let cmd = parse(
            TopLevel::Gc,
            &["--dry-run".into(), "--output".into(), "json".into()],
        )
        .unwrap();
        let status = cmd.execute(&ctx, CancellationToken::new()).await;
        assert_eq!(status, ExitStatus::Success);
    }
}
