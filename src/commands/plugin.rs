//! Owner operations for external plugins.
mod acquire;
mod action;
mod config;
mod exec;
use std::{
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
};

use chrono::Utc;
use noko_cliargs::{Scanner, Token};
use noko_plugin::{
    catalog,
    lifecycle::{InstallOptions, PluginAdmission, PluginLifecycle},
    manifest::PluginId,
    registry::PluginStore,
};
use tokio_util::sync::CancellationToken;

use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};

struct PluginCommand {
    operation: String,
    args: Vec<String>,
    project: bool,
    working_dir: Option<PathBuf>,
}

pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let operation = match scanner.next_token() {
        Some(Token::Positional(value)) => value,
        _ => return Err(UsageError(help(TopLevel::Plugin).into())),
    };
    let mut args = Vec::new();
    let mut project = false;
    let mut working_dir = None;
    while let Some(token) = scanner.next_token() {
        match token {
            Token::LongFlag(flag) if flag == "working-dir" => {
                working_dir = Some(PathBuf::from(
                    scanner
                        .consume_value(true)
                        .map_err(|e| UsageError(e.to_string()))?,
                ));
            }
            Token::LongFlag(flag) if flag == "scope" => {
                let scope = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                project = match scope.as_str() {
                    "user" => false,
                    "project" => true,
                    _ => return Err(UsageError("scope must be user or project".into())),
                };
            }
            Token::Positional(value) => args.push(value),
            Token::LongFlag(flag) => args.push(format!("--{flag}")),
            Token::ShortFlag(flag) => args.push(format!("-{flag}")),
            Token::AttachedValue { flag, value } => args.push(format!("--{flag}={value}")),
            Token::Terminator => args.push("--".into()),
        }
    }
    let valid = match operation.as_str() {
        "search" => args.len() <= 1,
        "download" => valid_download_args(&args),
        "install" | "uninstall" | "unlink" | "enable" | "disable" | "link" | "config-dir"
        | "log" => args.len() == 1,
        "update" => args.len() == 2,
        "list" => args.is_empty(),
        "action" => args.len() >= 2,
        "exec" => valid_exec_args(&args),
        "config" => config::valid_args(&args),
        _ => false,
    };
    if !valid {
        return Err(UsageError(help(TopLevel::Plugin).into()));
    }
    if matches!(operation.as_str(), "action" | "download") {
        let id = args
            .iter()
            .find(|arg| !arg.starts_with('-'))
            .ok_or_else(|| UsageError("missing plugin ID".into()))?;
        PluginId::parse(id).map_err(|error| UsageError(error.to_string()))?;
    }
    Ok(Box::new(PluginCommand {
        operation,
        args,
        project,
        working_dir,
    }))
}

fn valid_download_args(args: &[String]) -> bool {
    let names = args.iter().filter(|arg| !arg.starts_with('-')).count();
    names == 1
        && args
            .iter()
            .filter(|arg| arg.as_str() == "--dry-run")
            .count()
            <= 1
        && args
            .iter()
            .all(|arg| !arg.starts_with('-') || arg == "--dry-run")
}

fn valid_exec_args(args: &[String]) -> bool {
    let end = args
        .iter()
        .position(|arg| arg == "--")
        .unwrap_or(args.len());
    let options = &args[..end];
    let mut command_count = 0;
    let mut list = false;
    let mut offline = false;
    let mut sandbox = false;
    let mut iter = options.iter();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--list" if !list => list = true,
            "--offline" if !offline => offline = true,
            "--sandbox" if !sandbox && iter.next().is_some_and(|value| value == "auto") => {
                sandbox = true
            }
            value if !value.starts_with('-') => command_count += 1,
            _ => return false,
        }
    }
    command_count == 1 && !list || (list && command_count == 0 && end == args.len())
}

pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko plugin {search|download|install|uninstall|update|link|unlink|enable|disable|list|config-dir|config|action|exec|log} [arguments]"
}

impl Invocation for PluginCommand {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            // Resolve caller-selected roots before traversing any plugin-owned components.
            let mut command = *self;
            let canonical = || -> Result<Composition, String> {
                let home = ctx.home.canonicalize().map_err(|e| e.to_string())?;
                let app_root = match ctx.app_root.canonicalize() {
                    Ok(path) => path,
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                        let suffix = ctx
                            .app_root
                            .strip_prefix(&ctx.home)
                            .map_err(|e| e.to_string())?;
                        home.join(suffix)
                    }
                    Err(error) => return Err(error.to_string()),
                };
                Ok(Composition {
                    env: ctx.env.clone(),
                    home,
                    cwd: ctx.cwd.canonicalize().map_err(|e| e.to_string())?,
                    app_root,
                    executable: ctx.executable.clone(),
                })
            };
            let ctx = match canonical() {
                Ok(ctx) => ctx,
                Err(error) => {
                    eprintln!("{error}");
                    return ExitStatus::Failure;
                }
            };
            if let Some(path) = &command.working_dir {
                match path.canonicalize() {
                    Ok(path) => command.working_dir = Some(path),
                    Err(error) => {
                        eprintln!("{error}");
                        return ExitStatus::Failure;
                    }
                }
            }
            let self_ = &command;
            let ctx = &ctx;
            if self_.operation == "action"
                || self_.operation == "exec"
                || self_.operation == "download"
            {
                let work = self_.working_dir.as_deref().unwrap_or(&ctx.cwd);
                let result = if self_.operation == "action" {
                    action::run(ctx, work, &self_.args, cancel).await
                } else if self_.operation == "download" {
                    acquire::download(ctx, work, &self_.args, cancel).await
                } else {
                    exec::run(self_, ctx, cancel).await
                };
                return match result {
                    Ok(code) => ExitStatus::child(code),
                    Err(error) => match error {
                        exec::CliError::Usage(message) => {
                            eprintln!("{message}");
                            ExitStatus::Usage
                        }
                        exec::CliError::Failure(message) => {
                            eprintln!("{message}");
                            ExitStatus::Failure
                        }
                    },
                };
            }
            match self_.run(ctx) {
                Ok(()) => ExitStatus::Success,
                Err(message) => {
                    eprintln!("{message}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

impl PluginCommand {
    fn run(&self, ctx: &Composition) -> Result<(), String> {
        if self.operation == "search" {
            let query = self.args.first().map(String::as_str).unwrap_or("");
            let mut ids = std::collections::BTreeSet::new();
            for binding in catalog::retained_external_descriptors() {
                if binding.plugin_id.contains(query) {
                    ids.insert(binding.plugin_id);
                }
            }
            for id in ids {
                println!("{id}");
            }
            return Ok(());
        }
        if self.operation == "config" {
            return config::run(
                ctx,
                self.project,
                self.working_dir.as_deref().unwrap_or(&ctx.cwd),
                &self.args,
            );
        }
        let root = if self.project {
            self.working_dir
                .as_deref()
                .unwrap_or(&ctx.cwd)
                .join(".noko/plugins")
        } else {
            ctx.home.join(".noko/plugins")
        };
        if self.operation == "list" && !root.exists() {
            return Ok(());
        }
        let store = if self.operation == "list" || self.operation == "log" {
            PluginStore::open(&root)
        } else {
            PluginStore::create(&root)
        }
        .map_err(|e| e.to_string())?;
        if self.operation == "list" {
            for record in store.read().map_err(|e| e.to_string())?.records() {
                println!(
                    "{}\t{}",
                    record.id(),
                    if record.enabled() {
                        "enabled"
                    } else {
                        "disabled"
                    }
                );
            }
            return Ok(());
        }
        if self.operation == "config-dir" || self.operation == "log" {
            let id = PluginId::parse(&self.args[0]).map_err(|e| e.to_string())?;
            let paths = store.paths(&id);
            if self.operation == "config-dir" {
                println!("{}", paths.config.display());
            } else {
                print!(
                    "{}",
                    std::fs::read_to_string(paths.log_file()).map_err(|e| e.to_string())?
                );
            }
            return Ok(());
        }
        let admission = admission()?;
        let lifecycle = PluginLifecycle::new(&store, &admission);
        match self.operation.as_str() {
            "link" => {
                lifecycle
                    .link(Path::new(&self.args[0]), Utc::now())
                    .map_err(|e| e.to_string())?;
            }
            "install" => {
                lifecycle
                    .install_local(
                        Path::new(&self.args[0]),
                        Utc::now(),
                        InstallOptions::default(),
                    )
                    .map_err(|e| e.to_string())?;
            }
            "update" => {
                let id = PluginId::parse(&self.args[0]).map_err(|e| e.to_string())?;
                lifecycle
                    .update_local(
                        &id,
                        Path::new(&self.args[1]),
                        Utc::now(),
                        InstallOptions::default(),
                    )
                    .map_err(|e| e.to_string())?;
            }
            "uninstall" | "unlink" | "enable" | "disable" => {
                let id = PluginId::parse(&self.args[0]).map_err(|e| e.to_string())?;
                match self.operation.as_str() {
                    "uninstall" => {
                        lifecycle.uninstall(&id).map_err(|e| e.to_string())?;
                    }
                    "unlink" => {
                        lifecycle.unlink(&id).map_err(|e| e.to_string())?;
                    }
                    "enable" => lifecycle
                        .enable(&id, Utc::now())
                        .map_err(|e| e.to_string())?,
                    _ => lifecycle
                        .disable(&id, Utc::now())
                        .map_err(|e| e.to_string())?,
                }
            }
            _ => return Err("unsupported plugin operation".into()),
        }
        Ok(())
    }
}

pub(crate) fn store_exists(root: &Path) -> bool {
    [".registry.lock", "registry.json"].iter().any(|name| {
        match std::fs::symlink_metadata(root.join(name)) {
            Ok(_) => true,
            Err(error) => error.kind() != std::io::ErrorKind::NotFound,
        }
    })
}

fn admission() -> Result<PluginAdmission, String> {
    crate::composition::execution::host::plugin_admission().map_err(|e| e.message)
}

/// Install a signed release from the selected trusted catalog.
pub(crate) async fn install_from_registry(
    ctx: &Composition,
    registry: &str,
    id: &str,
    project: bool,
    cancel: CancellationToken,
) -> Result<(), String> {
    let trust = config::catalog_trust(ctx, &ctx.cwd)
        .map_err(|e| format!("{e:?}"))?
        .ok_or("plugin catalog endpoint is not configured")?;
    if trust.registry_id != registry {
        return Err("selected registry does not match trusted plugin catalog".into());
    }
    acquire::download_scoped(ctx, &ctx.cwd, &[id.to_owned()], cancel, project)
        .await
        .map_err(|e| format!("{e:?}"))?;
    Ok(())
}
