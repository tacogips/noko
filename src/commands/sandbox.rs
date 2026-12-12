//! Container registry and installation commands.
use super::{Invocation, Parsed, UsageError};
mod run;
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::{
        Composition,
        execution::container::{parse_runtime, runtime_name},
    },
};
use noko_cliargs::{Scanner, Token};
use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
use noko_sandbox::{
    ContainerError, ContainerInventory, ContainerRegistry, ContainerRegistryStore,
    ContainerRuntime, ContainerSelection, ContainerTarget, DefaultSelection,
};
use std::{
    collections::BTreeMap,
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
};
use tokio_util::sync::CancellationToken;

struct Command {
    operation: String,
    positional: Vec<String>,
    options: BTreeMap<String, Option<String>>,
    setup: bool,
}

pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    if top == TopLevel::Sandbox && argv.first().is_some_and(|s| s == "run") {
        return run::parse(&argv[1..]);
    }
    let mut scanner = Scanner::new(argv);
    if scanner.next_token() != Some(Token::Positional("container".into())) {
        return Err(UsageError(help(top).into()));
    }
    let setup = top == TopLevel::Setup;
    let operation = if setup {
        "setup".to_owned()
    } else if let Some(Token::Positional(s)) = scanner.next_token() {
        s
    } else {
        return Err(UsageError(help(top).into()));
    };
    let mut positional = Vec::new();
    let mut options = BTreeMap::new();
    while let Some(token) = scanner.next_token() {
        let (name, value) = match token {
            Token::Positional(s) => {
                positional.push(s);
                continue;
            }
            Token::LongFlag(s)
                if matches!(s.as_str(), "runtime" | "image" | "runner-path" | "output") =>
            {
                (
                    s,
                    Some(
                        scanner
                            .consume_value(true)
                            .map_err(|e| UsageError(e.to_string()))?,
                    ),
                )
            }
            Token::AttachedValue { flag, value }
                if matches!(
                    flag.as_str(),
                    "runtime" | "image" | "runner-path" | "output"
                ) && !value.is_empty() =>
            {
                (flag, Some(value))
            }
            Token::LongFlag(s) => (s, None),
            _ => return Err(UsageError(help(top).into())),
        };
        if options.insert(name, value).is_some() {
            return Err(UsageError("duplicate option".into()));
        }
    }
    let allowed = match operation.as_str() {
        "list" => &["output"][..],
        "register" => &["runtime", "image", "runner-path", "replace"],
        "remove" => &["force"],
        "default" => &["runtime", "image", "runner-path", "clear"],
        "show" => &["default", "resolve", "output"],
        "setup" if setup => &["dry-run", "print-script", "yes", "open-installer", "output"],
        _ => return Err(UsageError(help(top).into())),
    };
    if options.keys().any(|k| !allowed.contains(&k.as_str()))
        || options
            .get("output")
            .and_then(Option::as_deref)
            .is_some_and(|s| !matches!(s, "text" | "json"))
    {
        return Err(UsageError(help(top).into()));
    }
    let has = |s: &str| options.contains_key(s);
    let valid = match operation.as_str() {
        "list" => positional.is_empty(),
        "register" => positional.len() == 1 && has("runtime") && has("image"),
        "remove" => positional.len() == 1,
        "default" => {
            (positional.len() == 1 && options.is_empty())
                || (positional.is_empty() && has("clear") && options.len() == 1)
                || (positional.is_empty() && has("runtime") && has("image") && !has("clear"))
        }
        "show" => positional.len() <= 1 && !(has("default") && !positional.is_empty()),
        "setup" => {
            positional.is_empty()
                && ["dry-run", "print-script", "yes", "open-installer"]
                    .iter()
                    .filter(|s| has(s))
                    .count()
                    <= 1
        }
        _ => false,
    };
    if !valid {
        return Err(UsageError(help(top).into()));
    }
    if let Some(Some(runtime)) = options.get("runtime") {
        parse_runtime(runtime).map_err(UsageError)?;
    }
    if let Some(Some(path)) = options.get("runner-path")
        && !Path::new(path).is_absolute()
    {
        return Err(UsageError("runner path must be absolute".into()));
    }
    Ok(Box::new(Command {
        operation,
        positional,
        options,
        setup,
    }))
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    if top == TopLevel::Setup {
        "Usage: noko setup container [--dry-run | --print-script | --yes | --open-installer]"
    } else {
        "Usage: noko sandbox container {list|register|remove|default|show} [arguments]"
    }
}
impl Command {
    fn value(&self, name: &str) -> Option<&str> {
        self.options.get(name).and_then(Option::as_deref)
    }
    fn has(&self, name: &str) -> bool {
        self.options.contains_key(name)
    }
    fn default_selection(&self) -> Result<DefaultSelection, String> {
        Ok(DefaultSelection::Runtime {
            runtime: parse_runtime(self.value("runtime").ok_or("missing runtime")?)?,
            image: self.value("image").ok_or("missing image")?.into(),
            runner_path: self.value("runner-path").map(PathBuf::from),
        })
    }
    fn emit(&self, value: serde_json::Value) {
        if self.value("output") == Some("json") {
            println!("{value}");
        } else {
            render_text(&value);
        }
    }
    async fn run(
        &self,
        ctx: &Composition,
        cancel: CancellationToken,
    ) -> Result<(), (ExitStatus, String)> {
        let err = |e: String| (ExitStatus::Failure, e);
        if self.setup {
            return self.setup(cancel).await.map_err(err);
        }
        let writes = matches!(self.operation.as_str(), "register" | "remove" | "default");
        if writes {
            noko_fsafe::ensure_private_dir(
                &ctx.app_root,
                &noko_fsafe::PrivateDirOptions::default(),
            )
            .map_err(|e| err(format!("cannot create private application root: {e}")))?;
        }
        let mut store = ContainerRegistryStore::open(&ctx.app_root).map_err(|e| {
            if self.operation == "show" && self.has("resolve") {
                (ExitStatus::ContainerGuard, e.to_string())
            } else {
                err(e.to_string())
            }
        })?;
        match self.operation.as_str() {
            "register" => {
                let DefaultSelection::Runtime {
                    runtime,
                    image,
                    runner_path,
                } = self.default_selection().map_err(err)?
                else {
                    unreachable!()
                };
                store
                    .register(
                        &self.positional[0],
                        runtime,
                        image,
                        runner_path,
                        self.has("replace"),
                    )
                    .map_err(|e| err(e.to_string()))?;
            }
            "remove" => store
                .remove(&self.positional[0], self.has("force"))
                .map_err(|e| err(e.to_string()))?,
            "default" => {
                if self.has("clear") {
                    store.clear_default()
                } else if let Some(name) = self.positional.first() {
                    store.set_default(DefaultSelection::Profile(name.clone()))
                } else {
                    store.set_default(self.default_selection().map_err(err)?)
                }
                .map_err(|e| err(e.to_string()))?;
            }
            "list" => {
                let profiles: Vec<_> = store.list().iter().map(profile_json).collect();
                if self.value("output") == Some("json") {
                    self.emit(serde_json::json!({"containers": profiles}));
                } else {
                    self.emit(serde_json::json!(profiles));
                }
            }
            "show" if self.has("resolve") => {
                let selection = self
                    .positional
                    .first()
                    .map(|name| {
                        ContainerSelection::Concrete(ContainerTarget::Profile {
                            name: name.clone(),
                            image: None,
                            runner_path: None,
                        })
                    })
                    .unwrap_or(ContainerSelection::Default);
                let registry =
                    registry_snapshot(&store).map_err(|e| (ExitStatus::ContainerGuard, e))?;
                match registry.resolve(&selection, &ctx.env, &ContainerInventory::default()) {
                    Err(ContainerError::RuntimeUnavailable) => {}
                    Err(error) => return Err((ExitStatus::ContainerGuard, error.to_string())),
                    Ok(_) => unreachable!("an empty inventory cannot resolve a container"),
                }
                let inventory = crate::composition::execution::container::inventory(
                    ctx,
                    &store,
                    self.positional.first(),
                    cancel,
                )
                .await;
                let resolved =
                    registry
                        .resolve(&selection, &ctx.env, &inventory)
                        .map_err(|error| {
                            let profile_runtime = |name: &str| store.show(name).map(|p| p.runtime);
                            let runtime = match (self.positional.first(), store.default_view()) {
                                (Some(name), _) => profile_runtime(name),
                                (None, Some(DefaultSelection::Profile(name))) => {
                                    profile_runtime(&name)
                                }
                                (None, Some(DefaultSelection::Runtime { runtime, .. })) => {
                                    Some(runtime)
                                }
                                (None, None) => None,
                            };
                            let apple = runtime == Some(ContainerRuntime::AppleContainer);
                            let message =
                                if apple && matches!(error, ContainerError::RuntimeUnavailable) {
                                    format!(
                                        "Apple container runtime is not admitted: no runner; {}",
                                        crate::composition::execution::container::APPLE_RUNNER_HELP
                                    )
                                } else {
                                    error.to_string()
                                };
                            (ExitStatus::ContainerGuard, message)
                        })?;
                if resolved.runtime() == ContainerRuntime::AppleContainer {
                    return Err((
                        ExitStatus::ContainerGuard,
                        "Apple container runtime is not admitted".into(),
                    ));
                }
                self.emit(serde_json::json!({"runtime": runtime_name(resolved.runtime()), "image": resolved.image(), "runner_path": resolved.runner_path()}));
            }
            "show" => {
                if let Some(name) = self.positional.first() {
                    let profile = store
                        .show(name)
                        .ok_or_else(|| err("container profile unavailable".into()))?;
                    self.emit(profile_json(&profile));
                } else {
                    let default = store
                        .default_view()
                        .ok_or_else(|| err("no default container is configured".into()))?;
                    self.emit(default_json(default));
                }
            }
            _ => unreachable!(),
        }
        Ok(())
    }
}
fn profile_json(p: &noko_sandbox::ProfileView) -> serde_json::Value {
    serde_json::json!({"name":p.name,"runtime":runtime_name(p.runtime),"image":p.image,"runner_path":p.runner_path,"default":p.is_default})
}
fn default_json(d: DefaultSelection) -> serde_json::Value {
    match d {
        DefaultSelection::Profile(name) => serde_json::json!({"profile":name}),
        DefaultSelection::Runtime {
            runtime,
            image,
            runner_path,
        } => {
            serde_json::json!({"runtime":runtime_name(runtime),"image":image,"runner_path":runner_path})
        }
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            match self.run(ctx, cancel).await {
                Ok(()) => ExitStatus::Success,
                Err((status, message)) => {
                    eprintln!("{message}");
                    status
                }
            }
        })
    }
}

fn render_text(value: &serde_json::Value) {
    match value {
        serde_json::Value::Array(items) => {
            if items.is_empty() {
                println!("No container profiles configured.");
            }
            for item in items {
                render_text(item);
            }
        }
        serde_json::Value::Object(fields) => {
            for (key, value) in fields {
                let display = value
                    .as_str()
                    .map(str::to_owned)
                    .unwrap_or_else(|| value.to_string());
                println!("{}: {}", key.replace('_', " "), display);
            }
        }
        _ => println!("{value}"),
    }
}

// Reconstruct the validated in-memory registry without reopening the file.
fn registry_snapshot(store: &ContainerRegistryStore) -> Result<ContainerRegistry, String> {
    let mut profiles = toml::map::Map::new();
    for profile in store.list() {
        profiles.insert(
            profile.name,
            registration_value(profile.runtime, profile.image, profile.runner_path),
        );
    }
    let mut root = toml::map::Map::new();
    root.insert("profiles".into(), toml::Value::Table(profiles));
    if let Some(default) = store.default_view() {
        let value = match default {
            DefaultSelection::Profile(name) => toml::Value::String(name),
            DefaultSelection::Runtime {
                runtime,
                image,
                runner_path,
            } => registration_value(runtime, image, runner_path),
        };
        root.insert("default".into(), value);
    }
    let text = toml::to_string(&toml::Value::Table(root)).map_err(|e| e.to_string())?;
    ContainerRegistry::parse_toml(&text).map_err(|e| e.to_string())
}

fn registration_value(
    runtime: ContainerRuntime,
    image: String,
    runner: Option<PathBuf>,
) -> toml::Value {
    let mut value = toml::map::Map::new();
    value.insert(
        "runtime".into(),
        toml::Value::String(runtime_name(runtime).into()),
    );
    value.insert("image".into(), toml::Value::String(image));
    if let Some(path) = runner {
        value.insert(
            "runnerPath".into(),
            toml::Value::String(path.to_string_lossy().into_owned()),
        );
    }
    toml::Value::Table(value)
}

impl Command {
    async fn setup(&self, cancel: CancellationToken) -> Result<(), String> {
        let (runtime, url) = if cfg!(target_os = "macos") {
            (
                "apple-container",
                "https://github.com/apple/container/releases",
            )
        } else {
            ("podman", "https://podman.io/docs/installation")
        };
        let plan = format!(
            "# Install {runtime}\n# Official installer: {url}\n# No pinned installation command is available for this platform.\n"
        );
        if self.has("open-installer") {
            let opener = if cfg!(target_os = "macos") {
                "/usr/bin/open"
            } else {
                "/usr/bin/xdg-open"
            };
            let mut spec = CommandSpec::new(opener);
            spec.args.push(url.into());
            let output = SystemProcessRunner
                .run(spec, cancel)
                .await
                .map_err(|e| e.to_string())?;
            if output.exit_code != 0 || output.signaled {
                return Err("could not open installer".into());
            }
        } else if self.has("yes") {
            return Err("no pinned installation steps are available for this platform; use --open-installer".into());
        } else if self.value("output") == Some("json") && !self.has("print-script") {
            let mut output = serde_json::json!({"runtime":runtime,"installer":url,"script":plan});
            output.sort_all_objects();
            println!("{output}");
        } else {
            print!("{plan}");
        }
        Ok(())
    }
}
