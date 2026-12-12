//! Workflow package operations backed by the package transaction store.
use super::super::{Invocation, Parsed, UsageError};
use crate::{cli::exit::ExitStatus, composition::Composition};
use noko_cliargs::{Scanner, Token};
use noko_pkg::{
    archive, index, integrity, materialize,
    package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig, StoreError},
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
mod support;
mod sync;

use support::{typed_option, typed_path};

fn sorted(mut value: serde_json::Value) -> serde_json::Value {
    value.sort_all_objects();
    value
}

fn sort_registry_values(generated: &mut index::RegistryIndex) {
    for package in &mut generated.packages {
        for value in package
            .required_environment
            .iter_mut()
            .chain(&mut package.dependencies)
        {
            value.sort_all_objects();
        }
        if let Some(integrity) = &mut package.integrity {
            integrity.sort_all_objects();
        }
        for plugin in package.plugins.iter_mut().chain(&mut package.addons) {
            if let Some(execution) = &mut plugin.execution {
                execution.sort_all_objects();
            }
            for value in &mut plugin.capabilities {
                value.sort_all_objects();
            }
        }
    }
}

struct Command {
    /// The command words that selected this group.
    group: &'static str,
    operation: String,
    args: Vec<String>,
    options: BTreeMap<String, Option<String>>,
    repeated: BTreeMap<String, Vec<String>>,
}

pub(super) fn help() -> &'static str {
    "Usage: noko package <init|pack|validate|install|ci|list|search|status|update|remove|checkout|run|temp-run|publish|registry|sync> [arguments]"
}

fn registry_help() -> &'static str {
    "Usage: noko package registry <add|list|remove|index> [arguments]"
}

pub(super) fn parse(argv: &[String], group: &'static str) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let operation = match scanner.next_token() {
        Some(Token::Positional(value)) => value,
        _ => return Err(UsageError(help().into())),
    };
    let registry_action = if operation == "registry" {
        match scanner.next_token() {
            Some(Token::Positional(action))
                if matches!(action.as_str(), "add" | "list" | "remove" | "index") =>
            {
                Some(action)
            }
            _ => return Err(UsageError(registry_help().into())),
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
        if !allowed.contains(&format!("--{name}").as_str())
            && !(path == "noko package registry list" && name == "output")
        {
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
        if name == "output"
            && value
                .as_deref()
                .is_some_and(|v| !matches!(v, "text" | "json"))
        {
            return Err(UsageError("invalid package output format".into()));
        }
        if matches!(name.as_str(), "tag" | "backend" | "var") {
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
    if operation == "registry"
        && args.first().is_some_and(|action| action == "list")
        && args.len() != 1
    {
        return Err(UsageError(registry_help().into()));
    }
    Ok(Box::new(Command {
        group,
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
                let path = typed_path(&cwd, self.one()?)?;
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
                let path = typed_path(&cwd, source)?;
                let target = scope(ctx, &cwd, self.option("scope"))?;
                // Staging and relative lock references are based here.
                let base = &target.lock_root;
                let http = noko_pkg::search::registry_http_client();
                let selection = noko_pkg::registries::RegistrySelection {
                    registry: self.option("registry").map(str::to_owned),
                    registry_url: self.option("registry-url").map(str::to_owned),
                    local_path: self
                        .option("local-path")
                        .or_else(|| self.option("registry-local-path"))
                        .map(|path| typed_option(&cwd, path))
                        .transpose()?,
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
                    std::fs::create_dir_all(base).map_err(|e| e.to_string())?;
                    local::acquire_registry(record, base, cancel).await?
                } else if path.is_dir() {
                    std::fs::create_dir_all(base).map_err(|e| e.to_string())?;
                    materialize::source(&path, base, None).map_err(|e| e.to_string())?
                } else {
                    std::fs::create_dir_all(base).map_err(|e| e.to_string())?;
                    materialize::archive(&path, base, None, None).map_err(|e| e.to_string())?
                };
                let hook = sync::build_sync_hook(ctx, target.db_scope())?;
                let store = target.store().with_db_sync_hook(&hook);
                let mut materialized_sources = vec![materialized];
                // The branch each source was acquired with, if one was pinned.
                let mut branches = vec![None::<String>];
                if !self.flag("no-dependencies") {
                    let mut next = 0;
                    let mut seen = std::collections::BTreeSet::new();
                    while next < materialized_sources.len() {
                        let requirements = noko_pkg::install_plan::requirements(
                            materialized_sources[next].inspection(),
                        )
                        .map_err(|e| e.to_string())?;
                        next += 1;
                        for requirement in requirements {
                            if !seen.insert(requirement.package_id.clone())
                                || dependency_satisfied(
                                    &store,
                                    &target.root,
                                    &requirement.package_id,
                                )?
                            {
                                continue;
                            }
                            // As in Riela, a pinned registry or branch replaces
                            // the selection this dependency is resolved with.
                            let mut pinned = selection.clone();
                            if let Some(registry) = &requirement.registry {
                                pinned.registry = Some(registry.clone());
                                pinned.registry_url = None;
                            }
                            pinned.branch.clone_from(&requirement.branch);
                            let reselected = pinned != selection;
                            let pinned_records;
                            let records = if reselected || registry_records.is_empty() {
                                let found = discover()
                                    .discover(
                                        noko_pkg::search::DiscoveryCommand::List,
                                        &pinned,
                                        &Default::default(),
                                        false,
                                        cancel,
                                    )
                                    .await
                                    .map_err(|e| e.to_string())?;
                                if reselected {
                                    pinned_records = found;
                                    &pinned_records
                                } else {
                                    registry_records = found;
                                    &registry_records
                                }
                            } else {
                                &registry_records
                            };
                            let record = records
                                .iter()
                                .find(|r| r.package.name == requirement.package_id)
                                .ok_or_else(|| {
                                    format!(
                                        "dependency not found in registry: {}",
                                        requirement.package_id
                                    )
                                })?;
                            materialized_sources
                                .push(local::acquire_registry(record, base, cancel).await?);
                            branches.push(requirement.branch);
                        }
                    }
                }
                std::fs::create_dir_all(&target.root).map_err(|e| e.to_string())?;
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
                    .zip(&branches)
                    .map(|(materialized, branch)| InstallSource {
                        materialized,
                        expected_digest: materialized.inspection().digest(),
                        branch: branch.as_deref(),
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
                support::warn_branch_pins(
                    &result.lock,
                    materialized_sources
                        .iter()
                        .map(|source| source.inspection()),
                );
                for change in result.changes {
                    println!("{change:?}");
                }
                Ok(())
            }
            "remove" => {
                let target = scope(ctx, &cwd, self.option("scope"))?;
                let hook = sync::build_sync_hook(ctx, target.db_scope())?;
                let store = target.store().with_db_sync_hook(&hook);
                store.remove(self.one()?).map_err(|e| e.to_string())?;
                Ok(())
            }
            "list" | "status" => self.list_status(ctx, &cwd, cancel).await,
            "pack" => {
                let source = typed_path(&cwd, self.one()?)?;
                let dest = match self.option("destination") {
                    Some(path) => typed_path(&cwd, path)?,
                    None => source.with_extension("nokopkg"),
                };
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
            _ => Err(format!("unsupported package operation: {}", self.operation)),
        }
    }
    fn registry(&self, cwd: &Path) -> Result<(), String> {
        match self.args.first().map(String::as_str) {
            Some("add") => self.registry_add(cwd),
            Some("list") if self.args.len() == 1 => {
                let base = self.registry_base(cwd)?;
                let config = registries::read_registry_config(&base).map_err(|e| e.to_string())?;
                if self.flag("check") {
                    registries::select_registries(
                        &config,
                        &registries::RegistrySelection::default(),
                    )
                    .map_err(|e| e.to_string())?;
                }
                let rows: Vec<_> = config
                    .registries
                    .into_iter()
                    .filter(|r| {
                        self.option("registry").is_none_or(|id| id == r.id)
                            && self.option("registry-url").is_none_or(|url| url == r.url)
                    })
                    .collect();
                if self.option("output") == Some("json") {
                    println!("{}", sorted(serde_json::json!({"registries": rows})));
                } else {
                    for registry in rows {
                        println!("{} {}", registry.id, registry.url);
                    }
                }
                Ok(())
            }
            Some("remove") => self.registry_remove(cwd),
            Some("index") if self.args.len() == 2 => {
                if let Some(destination) = self.option("destination") {
                    let mut generated = index::generate_index(
                        &typed_path(cwd, &self.args[1])?,
                        self.option("registry").unwrap_or("local"),
                        self.option("registry-url"),
                    )
                    .map_err(|e| e.to_string())?;
                    sort_registry_values(&mut generated);
                    let mut bytes =
                        serde_json::to_vec_pretty(&generated).map_err(|e| e.to_string())?;
                    bytes.push(b'\n');
                    let path = typed_path(cwd, destination)?;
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
                    &typed_path(cwd, &self.args[1])?,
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
            _ => Err(registry_help().into()),
        }
    }
    /// The directory whose registry configuration a `registry` action uses.
    fn registry_base(&self, cwd: &Path) -> Result<PathBuf, String> {
        self.option("destination")
            .map_or_else(|| Ok(cwd.to_path_buf()), |path| typed_path(cwd, path))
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
            sorted(
                serde_json::json!({"name": view.name, "version": view.version, "digest": inspection.digest()})
            )
        ),
        _ => return Err("invalid output format".into()),
    };
    Ok(())
}
/// As in Riela, a dependency already installed in the target scope is neither
/// reacquired nor rewritten (even with `--overwrite`) nor re-walked; the install
/// planner still checks its kind and registry. A locked dependency whose tree is
/// missing or no longer matches its pin fails closed.
fn dependency_satisfied(store: &PackageStore<'_>, root: &Path, name: &str) -> Result<bool, String> {
    // A scope which was never initialized has nothing installed to read.
    if !root
        .join("packages/.packages.lock")
        .try_exists()
        .map_err(|e| e.to_string())?
    {
        return Ok(false);
    }
    let verified = store
        .read(true, |_, _, guard, snapshot| {
            let lock = snapshot.decoded_or_default()?;
            Ok(lock.packages.get(name).map(|entry| {
                guard
                    .root()
                    .open_dir(&index::package_filesystem_key(name))
                    .ok()
                    .and_then(|tree| integrity::inspect_pinned_package(&tree).ok())
                    .is_some_and(|found| {
                        entry
                            .trusted_digest()
                            .is_ok_and(|digest| digest == found.digest())
                    })
            }))
        })
        .map_err(|e| e.to_string())?;
    match verified {
        None => Ok(false),
        Some(true) => Ok(true),
        Some(false) => Err(StoreError::DependencyMismatch(name.into()).to_string()),
    }
}
struct PackageScope<'a> {
    root: PathBuf,
    /// Where the trusted lockfile lives, and the base of its relative
    /// `Source`/`Archive` references. As in Riela, the user lockfile does not
    /// depend on the working directory.
    lock_root: PathBuf,
    skill: SkillScope<'a>,
}
impl<'a> PackageScope<'a> {
    fn db_scope(&self) -> noko_store_sqlite::workflows::PackageScope {
        match self.skill {
            SkillScope::Project { .. } => noko_store_sqlite::workflows::PackageScope::Project,
            SkillScope::User { .. } => noko_store_sqlite::workflows::PackageScope::User,
        }
    }
    fn store(&self) -> PackageStore<'a> {
        PackageStore::new(
            StoreConfig::with_lockfile_root(self.root.clone(), self.lock_root.clone()),
            self.skill,
        )
    }
}
fn scope<'a>(
    ctx: &'a Composition,
    cwd: &'a Path,
    selected: Option<&str>,
) -> Result<PackageScope<'a>, String> {
    match selected.unwrap_or("project") {
        "project" => Ok(PackageScope {
            root: cwd.join(".noko"),
            lock_root: cwd.to_path_buf(),
            skill: SkillScope::Project {
                working_directory: cwd,
            },
        }),
        "user" => {
            let root = ctx.home.join(".noko");
            let target = PackageScope {
                lock_root: root.clone(),
                root,
                skill: SkillScope::User {
                    home_directory: &ctx.home,
                    codex_home: None,
                },
            };
            support::migrate_user_lockfile(&target, &ctx.home);
            Ok(target)
        }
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
            if self.operation == "sync" {
                if !self.args.is_empty() {
                    eprintln!("package: unexpected arguments for sync");
                    return ExitStatus::Usage;
                }
                let sync_scope = match sync::SyncScope::parse(self.option("scope")) {
                    Ok(scope) => scope,
                    Err(error) => {
                        eprintln!("package: {error}");
                        return ExitStatus::Usage;
                    }
                };
                let output_json = self.option("output") == Some("json");
                return match sync::run_sync(ctx, sync_scope, output_json) {
                    Ok(status) => status,
                    Err(error) => {
                        eprintln!("package: {error}");
                        ExitStatus::Failure
                    }
                };
            }
            if matches!(self.operation.as_str(), "run" | "temp-run") {
                let cwd = match self
                    .option("working-dir")
                    .map_or_else(|| Ok(ctx.cwd.clone()), |path| typed_path(&ctx.cwd, path))
                {
                    Ok(cwd) => cwd,
                    Err(error) => {
                        eprintln!("package: {error}");
                        return ExitStatus::Failure;
                    }
                };
                return match self.run_package(ctx, &cwd, &cancel).await {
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

#[cfg(test)]
mod index_order_tests {
    use super::sort_registry_values;

    #[test]
    fn registry_index_keeps_typed_order_and_sorts_embedded_values() {
        let mut index: noko_pkg::index::RegistryIndex = serde_json::from_str(
            r#"{"packages":[{"name":"p","directory":".","integrity":{"z":1,"a":2}}]}"#,
        )
        .unwrap();
        sort_registry_values(&mut index);
        assert_eq!(
            serde_json::to_string(&index).unwrap(),
            r#"{"packages":[{"name":"p","directory":".","kind":"workflow","tags":[],"backends":[],"workflowIds":[],"requiredEnvironment":[],"dependencies":[],"integrity":{"a":2,"z":1},"plugins":[],"addons":[]}]}"#
        );
    }
}
