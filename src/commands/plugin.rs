//! Owner operations for external plugins.
pub(crate) mod acquire;
mod action;
mod config;
mod exec;
pub(crate) mod launch_policy;
use std::{
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
};

use chrono::Utc;
use noko_cliargs::{Scanner, Token};
use noko_plugin::{
    catalog,
    lifecycle::{InstallOptions, LifecycleError, PluginAdmission, PluginLifecycle},
    manifest::PluginId,
    registry::{ManifestDigest, PluginStore, PluginTrustTier},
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
        "search" => match args.as_slice() {
            [] => true,
            [query] => !query.starts_with('-'),
            [output, format] => output == "--output" && matches!(format.as_str(), "text" | "json"),
            [query, output, format] => {
                !query.starts_with('-')
                    && output == "--output"
                    && matches!(format.as_str(), "text" | "json")
            }
            _ => false,
        },
        "download" => valid_download_args(&args),
        "install" | "link" => trust_args(&args, "--trust").is_some(),
        "trust" => trust_args(&args, "--tier").is_some_and(|(_, tier, _)| tier.is_some()),
        "uninstall" | "unlink" | "enable" | "disable" | "config-dir" | "log" => {
            args.len() == 1 && !args[0].starts_with('-')
        }
        "update" => {
            args.first().is_some_and(|id| !id.starts_with('-'))
                && trust_args(&args[1..], "--trust").is_some()
        }
        "list" => args.is_empty() || args == ["--output", "json"] || args == ["--output", "text"],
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

fn trust_args<'a>(
    args: &'a [String],
    flag: &str,
) -> Option<(&'a str, Option<PluginTrustTier>, bool)> {
    let mut iter = args.iter();
    let mut target = None;
    let mut tier = None;
    let mut yes = false;
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--yes" if !yes => yes = true,
            value
                if (value == flag || value.starts_with(&format!("{flag}="))) && tier.is_none() =>
            {
                let argument = if value == flag {
                    iter.next()?.as_str()
                } else {
                    value.strip_prefix(flag)?.strip_prefix('=')?
                };
                tier = Some(match argument {
                    "read" if flag == "--tier" => PluginTrustTier::Read,
                    "write" => PluginTrustTier::Write,
                    "emit" => PluginTrustTier::Emit,
                    _ => return None,
                });
            }
            value if !value.starts_with('-') && target.is_none() => target = Some(value),
            _ => return None,
        }
    }
    Some((target?, tier, yes))
}

fn manifest_scopes(
    manifest: &noko_plugin::manifest::PluginManifest,
) -> std::collections::BTreeSet<String> {
    manifest
        .actions()
        .iter()
        .flat_map(|x| &x.host_scopes)
        .chain(manifest.commands().iter().flat_map(|x| &x.host_scopes))
        .chain(manifest.events().iter().flat_map(|x| &x.host_scopes))
        .chain(manifest.startup().iter().flat_map(|x| &x.host_scopes))
        .cloned()
        .collect()
}

fn approve_source(
    admission: &PluginAdmission,
    source: &Path,
    tier: Option<PluginTrustTier>,
    yes: bool,
) -> Result<ManifestDigest, String> {
    use std::io::{IsTerminal, Write};
    let admitted = admission.admit(source).map_err(|e| e.to_string())?;
    let manifest = admitted.manifest();
    let scopes = manifest
        .actions()
        .iter()
        .flat_map(|x| &x.host_scopes)
        .chain(manifest.commands().iter().flat_map(|x| &x.host_scopes))
        .chain(manifest.events().iter().flat_map(|x| &x.host_scopes))
        .chain(manifest.startup().iter().flat_map(|x| &x.host_scopes))
        .collect::<std::collections::BTreeSet<_>>();
    let scopes = scopes.into_iter().cloned().collect::<Vec<_>>();
    eprintln!("Declared host scopes: {}", scopes.join(", "));
    let write_cwd = manifest
        .commands()
        .iter()
        .any(|command| command.cwd_access == Some(noko_plugin::manifest::CommandCwdAccess::Write));
    let required = launch_policy::required_tier(&scopes, write_cwd)?;
    eprintln!(
        "Required trust tier: {}",
        match required {
            noko_app_core::sandbox_policy::PluginBinaryTier::Read => "read",
            noko_app_core::sandbox_policy::PluginBinaryTier::Write => "write",
            _ => "emit",
        }
    );
    if write_cwd {
        eprintln!("Declared working directory access: write");
    }
    if tier.is_some() && !yes {
        if !std::io::stdin().is_terminal() {
            return Err("trust requires confirmation or --yes".into());
        }
        eprint!("Approve requested trust tier? [y/N] ");
        std::io::stderr().flush().map_err(|e| e.to_string())?;
        let mut answer = String::new();
        std::io::stdin()
            .read_line(&mut answer)
            .map_err(|e| e.to_string())?;
        if !matches!(answer.trim(), "y" | "Y" | "yes" | "YES") {
            return Err("trust approval declined".into());
        }
    }
    Ok(admitted.manifest_digest())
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
    let mut grant_cwd = false;
    let mut iter = options.iter();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--list" if !list => list = true,
            "--offline" if !offline => offline = true,
            "--sandbox" if !sandbox && iter.next().is_some_and(|value| value == "auto") => {
                sandbox = true
            }
            "--grant-cwd"
                if !grant_cwd
                    && iter
                        .next()
                        .is_some_and(|value| matches!(value.as_str(), "read" | "write")) =>
            {
                grant_cwd = true
            }
            value if !value.starts_with('-') => command_count += 1,
            _ => return false,
        }
    }
    command_count == 1 && !list || (list && !grant_cwd && command_count == 0 && end == args.len())
}

pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko plugin {search|download|install|uninstall|update|link|unlink|trust|enable|disable|list|config-dir|config|action|exec|log} [arguments]\n       noko plugin link|install <plugin> [--trust write|emit] [--yes]\n       noko plugin trust <id> --tier read|write|emit [--yes]\n       noko plugin list [--output text|json]\n       noko plugin config set-sandbox <true|false> [--release ID]"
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
                    parity_overrides: ctx.parity_overrides.clone(),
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
                        exec::CliError::Policy(error) => {
                            eprintln!("{error}");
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
            let query = self
                .args
                .first()
                .filter(|arg| !arg.starts_with('-'))
                .map(String::as_str)
                .unwrap_or("");
            let mut ids = std::collections::BTreeSet::new();
            for binding in catalog::retained_external_descriptors() {
                if binding.plugin_id.contains(query) {
                    ids.insert(binding.plugin_id);
                }
            }
            if self
                .args
                .windows(2)
                .any(|args| args == ["--output", "json"])
            {
                println!("{}", serde_json::json!({"plugins": ids}));
            } else {
                for id in ids {
                    println!("{id}");
                }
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
            if self.args == ["--output", "json"] {
                println!("[]");
            }
            return Ok(());
        }
        let store = if self.operation == "list" || self.operation == "log" {
            PluginStore::open(&root)
        } else {
            PluginStore::create(&root)
        }
        .map_err(|e| e.to_string())?;
        if self.operation == "list" {
            let registry = store.read().map_err(|e| e.to_string())?;
            let legacy = registry
                .records()
                .filter(|r| r.trust_tier().is_none())
                .map(|r| r.id().clone())
                .collect::<Vec<_>>();
            let mut migration_failures = Vec::new();
            if !legacy.is_empty() {
                let admission = admission(ctx)?;
                let lifecycle = PluginLifecycle::new(&store, &admission);
                for id in legacy {
                    if let Err(error) = lifecycle.migrate_legacy(&id) {
                        eprintln!("Warning: plugin {id} could not migrate its trust tier: {error}");
                        migration_failures.push(id);
                    }
                }
            }
            let has_notices = store
                .read()
                .map_err(|e| e.to_string())?
                .records()
                .any(|record| record.trust_tier_migrated());
            let notices = if has_notices {
                store
                    .update(|snapshot| {
                        let ids = snapshot
                            .records()
                            .filter(|r| r.trust_tier_migrated())
                            .map(|r| r.id().clone())
                            .collect::<Vec<_>>();
                        for id in &ids {
                            if let Some(record) = snapshot.get_mut(id) {
                                record.clear_trust_tier_migrated();
                            }
                        }
                        Ok(ids)
                    })
                    .map_err(|e| e.to_string())?
            } else {
                Vec::new()
            };
            for id in notices {
                eprintln!(
                    "Plugin {} migrated its trust tier; review with noko plugin trust",
                    id
                );
            }
            let registry = store.read().map_err(|e| e.to_string())?;
            if self.args == ["--output", "json"] {
                let admission = admission(ctx)?;
                let mut rows = Vec::new();
                for record in registry.records() {
                    if migration_failures.contains(record.id()) {
                        continue;
                    }
                    let plugin = admission
                        .admit(record.root_path())
                        .map_err(|e| e.to_string())?;
                    if plugin.manifest().id() != record.id()
                        || plugin.manifest_digest() != record.manifest_digest()
                    {
                        return Err("plugin registration changed".into());
                    }
                    let source = match record.source_kind() {
                        noko_plugin::registry::PluginSource::Installed => "installed",
                        noko_plugin::registry::PluginSource::Linked => "linked",
                    };
                    let mut row = serde_json::json!({"name": record.id().to_string(), "version": plugin.manifest().version().to_string(), "state": if record.enabled() { "enabled" } else { "disabled" }, "source": source});
                    row.sort_all_objects();
                    rows.push(row);
                }
                println!(
                    "{}",
                    serde_json::to_string(&rows).map_err(|e| e.to_string())?
                );
                return Ok(());
            }
            for record in registry.records() {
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
        let admission = admission(ctx)?;
        let lifecycle = PluginLifecycle::new(&store, &admission);
        match self.operation.as_str() {
            "link" => {
                let (source, tier, yes) =
                    trust_args(&self.args, "--trust").ok_or("invalid trust options")?;
                let approved = approve_source(&admission, Path::new(source), tier, yes)?;
                lifecycle
                    .link_with_approved_manifest(
                        Path::new(source),
                        Utc::now(),
                        tier.unwrap_or(PluginTrustTier::Read),
                        Some(approved),
                    )
                    .map_err(|e| e.to_string())?;
            }
            "install" => {
                let (source, tier, yes) =
                    trust_args(&self.args, "--trust").ok_or("invalid trust options")?;
                let incoming = admission
                    .admit(Path::new(source))
                    .map_err(|e| e.to_string())?;
                if store
                    .read()
                    .map_err(|e| e.to_string())?
                    .get(incoming.manifest().id())
                    .is_some()
                {
                    lifecycle
                        .migrate_legacy(incoming.manifest().id())
                        .map_err(|e| e.to_string())?;
                }
                let snapshot = store.read().map_err(|e| e.to_string())?;
                if let Some(previous) = snapshot.get(incoming.manifest().id()) {
                    let old = admission
                        .admit(previous.root_path())
                        .map_err(|e| e.to_string())?;
                    let old_scopes = manifest_scopes(old.manifest());
                    let new_scopes = manifest_scopes(incoming.manifest());
                    let write_cwd = incoming.manifest().commands().iter().any(|command| {
                        command.cwd_access == Some(noko_plugin::manifest::CommandCwdAccess::Write)
                    });
                    let required = launch_policy::required_tier(
                        &new_scopes.iter().cloned().collect::<Vec<_>>(),
                        write_cwd,
                    )?;
                    let ceiling = match previous
                        .trust_tier()
                        .ok_or("plugin trust tier unavailable")?
                    {
                        PluginTrustTier::Read => {
                            noko_app_core::sandbox_policy::PluginBinaryTier::Read
                        }
                        PluginTrustTier::Write => {
                            noko_app_core::sandbox_policy::PluginBinaryTier::Write
                        }
                        PluginTrustTier::Emit => {
                            noko_app_core::sandbox_policy::PluginBinaryTier::Admin
                        }
                    };
                    if required > ceiling {
                        eprintln!(
                            "Added scopes: {}",
                            new_scopes
                                .difference(&old_scopes)
                                .cloned()
                                .collect::<Vec<_>>()
                                .join(", ")
                        );
                        eprintln!(
                            "Removed scopes: {}",
                            old_scopes
                                .difference(&new_scopes)
                                .cloned()
                                .collect::<Vec<_>>()
                                .join(", ")
                        );
                        if tier.is_none() {
                            approve_source(
                                &admission,
                                Path::new(source),
                                Some(PluginTrustTier::Read),
                                yes,
                            )?;
                        }
                    }
                }
                let approved = approve_source(&admission, Path::new(source), tier, yes)?;
                let record = lifecycle
                    .install_local(Path::new(source), Utc::now(), InstallOptions::default())
                    .map_err(lifecycle_error_message)?;
                if record.manifest_digest() != approved {
                    return Err(
                        "plugin manifest changed after approval; installed with read trust".into(),
                    );
                }
                if let Some(tier) = tier {
                    lifecycle
                        .set_trust_if_unchanged(record.id(), tier, Some(&record))
                        .map_err(|e| e.to_string())?;
                }
            }
            "trust" => {
                let (id, tier, yes) =
                    trust_args(&self.args, "--tier").ok_or("invalid trust options")?;
                let id = PluginId::parse(id).map_err(|e| e.to_string())?;
                let snapshot = store.read().map_err(|e| e.to_string())?;
                let record = snapshot.get(&id).ok_or("plugin not registered")?;
                let requested = tier.ok_or("missing trust tier")?;
                let approval_snapshot = admission
                    .admit(record.root_path())
                    .map_err(|e| e.to_string())?;
                let approved_digests = approval_snapshot
                    .current_binary_digests()
                    .map_err(|e| e.to_string())?;
                let approved =
                    approve_source(&admission, record.root_path(), Some(requested), yes)?;
                if approved != record.manifest_digest()
                    || approved != approval_snapshot.manifest_digest()
                {
                    return Err("plugin manifest changed after approval".into());
                }
                lifecycle
                    .set_trust_with_approved_digests(
                        &id,
                        requested,
                        Some(record),
                        Some(&approved_digests),
                    )
                    .map_err(|e| e.to_string())?;
            }
            "update" => {
                let id = PluginId::parse(&self.args[0]).map_err(|e| e.to_string())?;
                let (source, tier, yes) =
                    trust_args(&self.args[1..], "--trust").ok_or("invalid trust options")?;
                lifecycle.migrate_legacy(&id).map_err(|e| e.to_string())?;
                let snapshot = store.read().map_err(|e| e.to_string())?;
                let record = snapshot.get(&id).ok_or("plugin not registered")?;
                let old = admission
                    .admit(record.root_path())
                    .map_err(|e| e.to_string())?;
                let new = admission
                    .admit(Path::new(source))
                    .map_err(|e| e.to_string())?;
                let old_scopes = manifest_scopes(old.manifest());
                let new_scopes = manifest_scopes(new.manifest());
                let added = new_scopes
                    .difference(&old_scopes)
                    .cloned()
                    .collect::<Vec<_>>();
                let removed = old_scopes
                    .difference(&new_scopes)
                    .cloned()
                    .collect::<Vec<_>>();
                let write_cwd = new.manifest().commands().iter().any(|command| {
                    command.cwd_access == Some(noko_plugin::manifest::CommandCwdAccess::Write)
                });
                let required = launch_policy::required_tier(
                    &new_scopes.iter().cloned().collect::<Vec<_>>(),
                    write_cwd,
                )?;
                let ceiling = match record.trust_tier().ok_or("plugin trust tier unavailable")? {
                    PluginTrustTier::Read => noko_app_core::sandbox_policy::PluginBinaryTier::Read,
                    PluginTrustTier::Write => {
                        noko_app_core::sandbox_policy::PluginBinaryTier::Write
                    }
                    _ => noko_app_core::sandbox_policy::PluginBinaryTier::Admin,
                };
                if required > ceiling || tier.is_some() {
                    eprintln!("Added scopes: {}", added.join(", "));
                    eprintln!("Removed scopes: {}", removed.join(", "));
                    let approved = approve_source(
                        &admission,
                        Path::new(source),
                        Some(tier.unwrap_or(PluginTrustTier::Read)),
                        yes,
                    )?;
                    if approved != new.manifest_digest() {
                        return Err("plugin manifest changed after approval".into());
                    }
                }
                let updated = lifecycle
                    .update_local(
                        &id,
                        Path::new(source),
                        Utc::now(),
                        InstallOptions::default(),
                    )
                    .map_err(|e| e.to_string())?;
                if updated.manifest_digest() != new.manifest_digest() {
                    return Err("plugin manifest changed after approval".into());
                }
                if let Some(tier) = tier {
                    lifecycle
                        .set_trust_if_unchanged(&id, tier, Some(&updated))
                        .map_err(|e| e.to_string())?;
                }
            }
            "uninstall" | "unlink" | "enable" | "disable" => {
                let id = PluginId::parse(&self.args[0]).map_err(|e| e.to_string())?;
                match self.operation.as_str() {
                    "uninstall" => {
                        let outcome = lifecycle
                            .uninstall_with_outcome(&id)
                            .map_err(|e| e.to_string())?;
                        if let Some(warning) = outcome.suppression_warning {
                            eprintln!("{warning}");
                        }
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

fn admission(ctx: &Composition) -> Result<PluginAdmission, String> {
    crate::composition::execution::host::plugin_admission(&ctx.home).map_err(|e| e.message)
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

fn lifecycle_error_message(error: LifecycleError) -> String {
    error.to_string()
}

#[cfg(test)]
mod trust_args_tests {
    use super::*;

    #[test]
    fn install_reports_registry_lock_timeout() {
        let error = LifecycleError::Registry(noko_plugin::registry::RegistryError::LockTimeout);
        let message = lifecycle_error_message(error);
        assert!(message.contains("plugin registry lock timed out"));
        assert!(!message.contains("plugin build failed"));
    }

    #[test]
    fn parses_trust_options_and_rejects_invalid_combinations() {
        let args = |values: &[&str]| values.iter().map(|v| (*v).to_owned()).collect::<Vec<_>>();
        assert_eq!(
            trust_args(&args(&["fixture", "--trust=write", "--yes"]), "--trust"),
            Some(("fixture", Some(PluginTrustTier::Write), true))
        );
        assert_eq!(
            trust_args(&args(&["fixture", "--tier", "emit"]), "--tier"),
            Some(("fixture", Some(PluginTrustTier::Emit), false))
        );
        assert_eq!(
            trust_args(&args(&["fixture", "--tier", "write", "--yes"]), "--tier"),
            Some(("fixture", Some(PluginTrustTier::Write), true))
        );
        assert!(trust_args(&args(&["fixture", "--trust", "read"]), "--trust").is_none());
        assert!(trust_args(&args(&["fixture", "--tier=write", "--tier=emit"]), "--tier").is_none());
    }
}
