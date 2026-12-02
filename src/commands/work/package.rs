//! Workflow package operations backed by the package transaction store.
use super::super::{Invocation, Parsed, UsageError};
use crate::{cli::exit::ExitStatus, composition::Composition};
use noko_cliargs::{Scanner, Token};
use noko_pkg::{
    archive, index, integrity, materialize,
    package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig},
    registries,
    scanner::{ContainerRequest, Mode},
    skills::SkillScope,
};
use std::{
    collections::BTreeMap,
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
};
use tokio_util::sync::CancellationToken;

mod execute;
mod local;
mod publish;

struct Command {
    operation: String,
    args: Vec<String>,
    options: BTreeMap<String, Option<String>>,
    repeated: BTreeMap<String, Vec<String>>,
}

pub(super) fn help() -> &'static str {
    "Usage: noko package <init|pack|validate|install|ci|list|search|status|update|remove|checkout|run|temp-run|publish|registry> [arguments]"
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let operation = match scanner.next_token() {
        Some(Token::Positional(value)) => value,
        _ => return Err(UsageError(help().into())),
    };
    let registry_action = if operation == "registry" {
        match scanner.next_token() {
            Some(Token::Positional(action)) => Some(action),
            _ => return Err(UsageError(help().into())),
        }
    } else {
        None
    };
    let path = registry_action.as_ref().map_or_else(
        || format!("noko package {operation}"),
        |action| format!("noko package registry {action}"),
    );
    let allowed = crate::cli::inventory::cli_inventory()
        .into_iter()
        .find(|(name, _)| *name == path)
        .map(|(_, options)| options)
        .or_else(|| {
            (path == "noko package registry remove").then_some(&[
                "--destination",
                "--registry",
                "--registry-url",
                "--check",
            ])
        })
        .ok_or_else(|| UsageError(help().into()))?;
    let mut args = registry_action.into_iter().collect::<Vec<_>>();
    let mut options = BTreeMap::new();
    let mut repeated: BTreeMap<String, Vec<String>> = BTreeMap::new();
    while let Some(token) = scanner.next_token() {
        let (name, attached) = match token {
            Token::Positional(value) => {
                args.push(value);
                continue;
            }
            Token::LongFlag(name) => (name, None),
            Token::AttachedValue { flag, value } => (flag, Some(value)),
            _ => return Err(UsageError(help().into())),
        };
        if !allowed.contains(&format!("--{name}").as_str()) {
            return Err(UsageError(format!("unknown option --{name}")));
        }
        let value = if bool_option(&name) {
            if attached.is_some() {
                return Err(UsageError(help().into()));
            }
            None
        } else {
            let value = match attached {
                Some(value) if !value.is_empty() => value,
                Some(_) => return Err(UsageError(help().into())),
                None => scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?,
            };
            Some(value)
        };
        if matches!(name.as_str(), "tag" | "backend") {
            repeated
                .entry(name.clone())
                .or_default()
                .push(value.clone().expect("value option"));
            options.insert(name, value);
            continue;
        }
        if options.insert(name, value).is_some() {
            return Err(UsageError("duplicate package option".into()));
        }
    }
    if operation == "registry"
        && !args
            .first()
            .is_some_and(|s| matches!(s.as_str(), "add" | "list" | "remove" | "index"))
    {
        return Err(UsageError(help().into()));
    }
    Ok(Box::new(Command {
        operation,
        args,
        options,
        repeated,
    }))
}
fn bool_option(s: &str) -> bool {
    matches!(
        s,
        "overwrite"
            | "locked"
            | "no-dependencies"
            | "refresh"
            | "all"
            | "dry-run"
            | "create-pr"
            | "yes"
            | "check"
            | "save-instance"
            | "disable-default-loop-guard"
            | "from-registry"
            | "stall-recovery"
            | "no-stall-recovery"
            | "supervisor-mode"
            | "no-supervisor-mode"
    )
}
impl Command {
    fn option(&self, name: &str) -> Option<&str> {
        self.options.get(name).and_then(Option::as_deref)
    }
    fn values(&self, name: &str) -> Vec<String> {
        self.repeated.get(name).cloned().unwrap_or_default()
    }
    fn flag(&self, name: &str) -> bool {
        self.options.contains_key(name)
    }
    fn one(&self) -> Result<&str, String> {
        if self.args.len() == 1 {
            Ok(&self.args[0])
        } else {
            Err("expected one package argument".into())
        }
    }
    async fn run(&self, ctx: &Composition, cancel: &CancellationToken) -> Result<(), String> {
        let cwd = self
            .option("working-dir")
            .map_or_else(|| ctx.cwd.clone(), |path| ctx.cwd.join(path));
        let cwd = cwd.canonicalize().map_err(|e| e.to_string())?;
        match self.operation.as_str() {
            "validate" => {
                let path = cwd.join(self.one()?);
                let staged;
                let inspection = if path.is_dir() {
                    integrity::inspect_package(&path).map_err(|e| e.to_string())?
                } else {
                    staged =
                        materialize::archive(&path, &cwd, None, None).map_err(|e| e.to_string())?;
                    return show_inspection(staged.inspection(), self.option("output"));
                };
                show_inspection(&inspection, self.option("output"))
            }
            "install" => {
                if self.flag("locked") {
                    return self.ci(ctx, &cwd).await;
                }
                if self.args.len() > 1 || (self.option("source").is_some() && !self.args.is_empty())
                {
                    return Err("expected one local package source".into());
                }
                let source = self
                    .option("source")
                    .or_else(|| self.args.first().map(String::as_str))
                    .ok_or("missing package source")?;
                let path = cwd.join(source);
                let http = noko_pkg::search::registry_http_client();
                let selection = noko_pkg::registries::RegistrySelection {
                    registry: self.option("registry").map(str::to_owned),
                    registry_url: self.option("registry-url").map(str::to_owned),
                    local_path: self
                        .option("local-path")
                        .or_else(|| self.option("registry-local-path"))
                        .map(PathBuf::from),
                    ..Default::default()
                };
                let discover = || noko_pkg::search::RegistryDiscovery::new(&cwd, &ctx.home, &http);
                let use_registry = !path.exists()
                    || self.flag("registry")
                    || self.flag("registry-url")
                    || self.flag("local-path")
                    || self.flag("registry-local-path");
                let mut registry_records = Vec::new();
                let materialized = if use_registry {
                    registry_records = discover()
                        .discover(
                            noko_pkg::search::DiscoveryCommand::List,
                            &selection,
                            &Default::default(),
                            false,
                            cancel,
                        )
                        .await
                        .map_err(|e| e.to_string())?;
                    let record = registry_records
                        .iter()
                        .find(|r| r.package.name == source)
                        .ok_or("package not found in registry")?;
                    local::acquire_registry(record, &cwd, cancel).await?
                } else if path.is_dir() {
                    materialize::source(&path, &cwd, None).map_err(|e| e.to_string())?
                } else {
                    materialize::archive(&path, &cwd, None, None).map_err(|e| e.to_string())?
                };
                let mut materialized_sources = vec![materialized];
                if !self.flag("no-dependencies") {
                    let mut next = 0;
                    let mut seen = std::collections::BTreeSet::new();
                    while next < materialized_sources.len() {
                        let requirements = noko_pkg::install_plan::requirements(
                            materialized_sources[next].inspection(),
                        )
                        .map_err(|e| e.to_string())?;
                        next += 1;
                        if !requirements.is_empty() && registry_records.is_empty() {
                            registry_records = discover()
                                .discover(
                                    noko_pkg::search::DiscoveryCommand::List,
                                    &selection,
                                    &Default::default(),
                                    false,
                                    cancel,
                                )
                                .await
                                .map_err(|e| e.to_string())?;
                        }
                        for requirement in requirements {
                            if !seen.insert(requirement.package_id.clone()) {
                                continue;
                            }
                            let record = registry_records
                                .iter()
                                .find(|r| {
                                    r.package.name == requirement.package_id
                                        && requirement
                                            .registry
                                            .as_ref()
                                            .is_none_or(|id| id == &r.registry_id)
                                })
                                .ok_or_else(|| {
                                    format!(
                                        "dependency not found in registry: {}",
                                        requirement.package_id
                                    )
                                })?;
                            materialized_sources
                                .push(local::acquire_registry(record, &cwd, cancel).await?);
                        }
                    }
                }
                let (root, skill) = scope(ctx, &cwd, self.option("scope"))?;
                std::fs::create_dir_all(&root).map_err(|e| e.to_string())?;
                let store =
                    PackageStore::new(StoreConfig::with_lockfile_root(root, cwd.clone()), skill);
                let mode = match self.option("pre-install-check").unwrap_or("off") {
                    "off" => Mode::Off,
                    "warn" => Mode::Warn,
                    "reject" => Mode::Reject,
                    _ => return Err("invalid pre-install-check".into()),
                };
                let container = match self.option("pre-install-check-container").unwrap_or("off") {
                    "off" => ContainerRequest::Off,
                    "docker" => ContainerRequest::Docker,
                    "podman" => ContainerRequest::Podman,
                    "auto" => ContainerRequest::Auto,
                    _ => return Err("invalid pre-install-check-container".into()),
                };
                let inputs: Vec<_> = materialized_sources
                    .iter()
                    .map(|materialized| InstallSource {
                        materialized,
                        expected_digest: materialized.inspection().digest(),
                        branch: None,
                    })
                    .collect();
                let result = store
                    .install(
                        &inputs,
                        OperationOptions {
                            overwrite: self.flag("overwrite"),
                            scan_mode: mode,
                            container,
                        },
                        |_| false,
                    )
                    .map_err(|e| e.to_string())?;
                for change in result.changes {
                    println!("{change:?}");
                }
                Ok(())
            }
            "remove" => {
                let (root, skill) = scope(ctx, &cwd, self.option("scope"))?;
                let store =
                    PackageStore::new(StoreConfig::with_lockfile_root(root, cwd.clone()), skill);
                store.remove(self.one()?).map_err(|e| e.to_string())?;
                Ok(())
            }
            "list" | "status" => self.list_status(ctx, &cwd, cancel).await,
            "pack" => {
                let source = cwd.join(self.one()?);
                let dest = self
                    .option("destination")
                    .map_or_else(|| source.with_extension("nokopkg"), |p| cwd.join(p));
                if dest.exists() && !self.flag("overwrite") {
                    return Err("destination exists; use --overwrite".into());
                }
                let temporary = tempfile::Builder::new()
                    .prefix(".noko-pack-")
                    .tempdir_in(dest.parent().ok_or("invalid destination")?)
                    .map_err(|e| e.to_string())?;
                let staged = temporary.path().join("package.nokopkg");
                archive::pack_package_archive(
                    &source,
                    &staged,
                    archive::ArchiveMethod::Deflate,
                    None,
                )
                .map_err(|e| e.to_string())?;
                if self.flag("overwrite") {
                    std::fs::rename(&staged, &dest).map_err(|e| e.to_string())?;
                } else {
                    std::fs::hard_link(&staged, &dest).map_err(|e| e.to_string())?;
                }
                Ok(())
            }
            "init" => self.init(&cwd),
            "ci" => self.ci(ctx, &cwd).await,
            "update" => self.update(ctx, &cwd).await,
            "checkout" => self.checkout(ctx, &cwd).await,
            "publish" => self.publish(ctx, &cwd).await,
            "run" | "temp-run" => unreachable!("run handled by execute"),
            "search" => self.search(ctx, &cwd, cancel).await,
            "registry" => self.registry(&cwd),
            _ => Err(format!("package {} is not yet available", self.operation)),
        }
    }
    fn registry(&self, cwd: &Path) -> Result<(), String> {
        match self.args.first().map(String::as_str) {
            Some("add") => self.registry_add(cwd),
            Some("list") if self.args.len() == 1 => {
                let base = self
                    .option("destination")
                    .map_or_else(|| cwd.to_path_buf(), |p| cwd.join(p));
                let config = registries::read_registry_config(&base).map_err(|e| e.to_string())?;
                if self.flag("check") {
                    registries::select_registries(
                        &config,
                        &registries::RegistrySelection::default(),
                    )
                    .map_err(|e| e.to_string())?;
                }
                for registry in config.registries.into_iter().filter(|r| {
                    self.option("registry").is_none_or(|id| id == r.id)
                        && self.option("registry-url").is_none_or(|url| url == r.url)
                }) {
                    println!("{} {}", registry.id, registry.url);
                }
                Ok(())
            }
            Some("remove") => self.registry_remove(cwd),
            Some("index") if self.args.len() == 2 => {
                if let Some(destination) = self.option("destination") {
                    let generated = index::generate_index(
                        &cwd.join(&self.args[1]),
                        self.option("registry").unwrap_or("local"),
                        self.option("registry-url"),
                    )
                    .map_err(|e| e.to_string())?;
                    let mut bytes =
                        serde_json::to_vec_pretty(&generated).map_err(|e| e.to_string())?;
                    bytes.push(b'\n');
                    let path = cwd.join(destination);
                    if self.flag("check") {
                        if std::fs::read(path).map_err(|e| e.to_string())? != bytes {
                            return Err("registry index is stale".into());
                        }
                    } else {
                        std::fs::write(path, bytes).map_err(|e| e.to_string())?;
                    }
                    return Ok(());
                }
                index::update_index(
                    &cwd.join(&self.args[1]),
                    self.option("registry").unwrap_or("local"),
                    self.option("registry-url"),
                    if self.flag("check") {
                        index::IndexMode::Check
                    } else {
                        index::IndexMode::Write
                    },
                )
                .map_err(|e| e.to_string())?;
                Ok(())
            }
            _ => Err("package registry operation is not yet available".into()),
        }
    }
}
fn show_inspection(
    inspection: &integrity::PackageInspection,
    output: Option<&str>,
) -> Result<(), String> {
    let view: noko_registry::PackageManifestView =
        inspection.registry_view(None).map_err(|e| e.to_string())?;
    match output.unwrap_or("text") {
        "text" => println!("{} {} {}", view.name, view.version, inspection.digest()),
        "json" => println!(
            "{}",
            serde_json::json!({"name": view.name, "version": view.version, "digest": inspection.digest()})
        ),
        _ => return Err("invalid output format".into()),
    };
    Ok(())
}
fn scope<'a>(
    ctx: &'a Composition,
    cwd: &'a Path,
    selected: Option<&str>,
) -> Result<(PathBuf, SkillScope<'a>), String> {
    match selected.unwrap_or("project") {
        "project" => Ok((
            cwd.join(".noko"),
            SkillScope::Project {
                working_directory: cwd,
            },
        )),
        "user" => Ok((
            ctx.home.join(".noko"),
            SkillScope::User {
                home_directory: &ctx.home,
                codex_home: None,
            },
        )),
        _ => Err("scope must be project or user".into()),
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if matches!(self.operation.as_str(), "run" | "temp-run") {
                let cwd = self
                    .option("working-dir")
                    .map_or_else(|| ctx.cwd.clone(), |p| ctx.cwd.join(p));
                return match self.run_package(ctx, &cwd, &cancel) {
                    Ok(status) => status,
                    Err(error) => {
                        eprintln!("package: {error}");
                        ExitStatus::Failure
                    }
                };
            }
            match self.run(ctx, &cancel).await {
                Ok(()) => ExitStatus::Success,
                Err(error) => {
                    eprintln!("package: {error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}
