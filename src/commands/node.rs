//! Workflow plugin catalog and installation commands.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use std::{collections::BTreeSet, future::Future, path::Path, pin::Pin};
use tokio_util::sync::CancellationToken;

struct NodeCommand {
    action: String,
    operand: Option<String>,
    scope: String,
    registry: Option<String>,
    source: Option<String>,
    refresh: bool,
    output: String,
}

pub(crate) fn help(_: TopLevel) -> &'static str {
    "Usage: noko node {search|list|install|run} [arguments]\n  search|list [query] --scope auto|project|user --registry ID --refresh --output json|text|table\n  install <plugin> --scope project|user --registry ID --source PATH\n  run <plugin> [options]"
}
struct NodeHelp(String);

impl Invocation for NodeHelp {
    fn execute<'a>(
        self: Box<Self>,
        _: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            println!("{}", self.0);
            ExitStatus::Success
        })
    }
}

pub(crate) fn parse(_: TopLevel, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let action = match scanner.next_token() {
        Some(Token::Positional(s)) => s,
        _ => return Err(UsageError(help(TopLevel::Node).into())),
    };
    if argv[1..].iter().any(|arg| arg == "--help" || arg == "-h") {
        let options = match action.as_str() {
            "search" | "list" => "--scope --registry --refresh --output",
            "install" => "--scope --registry --source",
            "run" => {
                "--variables --mock-scenario --config --env --sandbox --sandbox-options --sandbox-allow-plugin-bin --sandbox-deny-plugin-bin --sandbox-plugin-max-tier --output"
            }
            _ => return Err(UsageError(help(TopLevel::Node).into())),
        };
        return Ok(Box::new(NodeHelp(format!(
            "Usage: noko node {action} [arguments]\nOptions: {options}"
        ))));
    }
    if action == "run" {
        return super::rrun::parse(TopLevel::Rrun, &argv[1..]);
    }
    if !matches!(action.as_str(), "search" | "list" | "install") {
        return Err(UsageError(help(TopLevel::Node).into()));
    }
    let mut cmd = NodeCommand {
        action,
        operand: None,
        scope: "auto".into(),
        registry: None,
        source: None,
        refresh: false,
        output: "text".into(),
    };
    let mut seen = BTreeSet::new();
    while let Some(token) = scanner.next_token() {
        let (name, value) = match token {
            Token::Positional(s) if cmd.operand.is_none() => {
                cmd.operand = Some(s);
                continue;
            }
            Token::LongFlag(s) if s == "refresh" => {
                if !seen.insert(s) || cmd.action == "install" {
                    return Err(UsageError("invalid --refresh".into()));
                }
                cmd.refresh = true;
                continue;
            }
            Token::LongFlag(s) => {
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                (s, value)
            }
            Token::AttachedValue { flag, value } if !value.is_empty() => (flag, value),
            _ => return Err(UsageError("invalid node arguments".into())),
        };
        if !seen.insert(name.clone()) {
            return Err(UsageError(format!("duplicate --{name}")));
        }
        match name.as_str() {
            "scope" if matches!(value.as_str(), "auto" | "project" | "user") => cmd.scope = value,
            "registry" => cmd.registry = Some(value),
            "source" if cmd.action == "install" => cmd.source = Some(value),
            "output"
                if cmd.action != "install"
                    && matches!(value.as_str(), "json" | "text" | "table") =>
            {
                cmd.output = value
            }
            _ => return Err(UsageError(format!("invalid option --{name}"))),
        }
    }
    if cmd.action == "install" && cmd.operand.is_none() {
        return Err(UsageError("node install requires a plugin".into()));
    }
    Ok(Box::new(cmd))
}
impl Invocation for NodeCommand {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.action == "install" {
                let source = self.source.as_deref().or(self.operand.as_deref());
                if source.is_some_and(|path| {
                    let path = ctx.cwd.join(path);
                    path.join("noko-package.json").is_file()
                        || path.join("riela-package.json").is_file()
                }) {
                    eprintln!(
                        "workflow packages must be installed with noko package install <path>"
                    );
                    return ExitStatus::Usage;
                }
            }
            match self.run(ctx, &cancel).await {
                Ok(()) => ExitStatus::Success,
                Err(e) => {
                    eprintln!("{e}");
                    ExitStatus::Failure
                }
            }
        })
    }
}
impl NodeCommand {
    async fn run(&self, ctx: &Composition, cancel: &CancellationToken) -> Result<(), String> {
        if self.action == "install" {
            if self.source.is_none() && self.registry.is_some() {
                let id = self.operand.clone().ok_or("missing plugin identifier")?;
                let selected = self.registry.as_deref().ok_or("missing registry")?;
                super::plugin::install_from_registry(
                    ctx,
                    selected,
                    &id,
                    self.scope == "project",
                    cancel.clone(),
                )
                .await?;
                return Ok(());
            }
            let root = if self.scope == "project" {
                ctx.cwd.join(".noko/plugins")
            } else {
                ctx.home.join(".noko/plugins")
            };
            let store =
                noko_plugin::registry::PluginStore::create(&root).map_err(|e| e.to_string())?;
            let admission = crate::composition::execution::host::plugin_admission(&ctx.home)
                .map_err(|e| e.message)?;
            let discovered_source = if self.source.is_none() && self.registry.is_some() {
                let client = noko_pkg::search::registry_http_client();
                let discovery =
                    noko_pkg::search::RegistryDiscovery::new(&ctx.cwd, &ctx.home, &client);
                let selection = noko_pkg::registries::RegistrySelection {
                    registry: self.registry.clone(),
                    ..Default::default()
                };
                let records = discovery
                    .discover(
                        noko_pkg::search::DiscoveryCommand::Search,
                        &selection,
                        &Default::default(),
                        false,
                        cancel,
                    )
                    .await
                    .map_err(|e| e.to_string())?;
                let id = self.operand.as_deref().ok_or("missing plugin identifier")?;
                let mut matches = Vec::new();
                for record in records {
                    for plugin in &record.package.plugins {
                        if plugin.name == id
                            && let Some(path) = &plugin.source_path
                        {
                            let root =
                                record.root.path.canonicalize().map_err(|e| e.to_string())?;
                            let candidate = root
                                .join(&record.package.directory)
                                .join(path)
                                .canonicalize()
                                .map_err(|e| e.to_string())?;
                            if !candidate.starts_with(&root) {
                                return Err("registry plugin source escapes its root".into());
                            }
                            matches.push(candidate);
                        }
                    }
                }
                if matches.len() != 1 {
                    return Err("registry plugin source missing or ambiguous".into());
                }
                matches.pop()
            } else {
                None
            };
            let source = self
                .source
                .as_deref()
                .map(Path::new)
                .or(discovered_source.as_deref())
                .or_else(|| self.operand.as_deref().map(Path::new))
                .ok_or("missing source")?;
            if self.source.is_some() || discovered_source.is_some() {
                let admitted = admission.admit(source).map_err(|e| e.to_string())?;
                if Some(admitted.manifest().id().to_string().as_str()) != self.operand.as_deref() {
                    return Err("plugin source does not match requested identifier".into());
                }
            }
            noko_plugin::lifecycle::PluginLifecycle::new(&store, &admission)
                .install_local(source, chrono::Utc::now(), Default::default())
                .map_err(|e| e.to_string())?;
            return Ok(());
        }
        let query = self.operand.as_deref().unwrap_or("");
        let mut ids = BTreeSet::new();
        ids.extend(
            noko_plugin::catalog::BUILTIN_WORKFLOW_IDS
                .iter()
                .copied()
                .filter(|id| id.contains(query))
                .map(str::to_owned),
        );
        if self.action == "search" {
            ids.extend(
                noko_plugin::catalog::BUILTIN_WORKFLOW_IDS
                    .iter()
                    .copied()
                    .filter(|id| id.contains(query))
                    .map(str::to_owned),
            );
            ids.extend(
                noko_plugin::catalog::retained_external_descriptors()
                    .filter(|b| b.workflow_id.contains(query))
                    .map(|b| b.workflow_id.to_owned()),
            );
        } else {
            for (scope, root) in [
                ("user", ctx.home.join(".noko/plugins")),
                ("project", ctx.cwd.join(".noko/plugins")),
            ] {
                if self.scope != "auto" && self.scope != scope {
                    continue;
                }
                if !super::plugin::store_exists(&root) {
                    continue;
                }
                let store =
                    noko_plugin::registry::PluginStore::open(&root).map_err(|e| e.to_string())?;
                let admission = crate::composition::execution::host::plugin_admission(&ctx.home)
                    .map_err(|e| e.message)?;
                let snapshot = store.read().map_err(|e| e.to_string())?;
                let lifecycle = noko_plugin::lifecycle::PluginLifecycle::new(&store, &admission);
                for record in snapshot.records().filter(|r| r.enabled()) {
                    let admitted = lifecycle
                        .admit_enabled(record.id())
                        .map_err(|e| e.to_string())?;
                    for action in admitted.manifest().actions() {
                        ids.extend(
                            action
                                .workflow_ids
                                .iter()
                                .filter(|id| id.contains(query))
                                .cloned(),
                        );
                    }
                }
            }
        }
        if self.registry.is_some() || self.refresh {
            // Test-only endpoint override, restricted to loopback for isolated mock registries.
            let test_origin = ctx.env.get("NOKO_TEST_REGISTRY_RAW_ORIGIN").cloned();
            let client = if test_origin.is_some() {
                noko_httpx::HttpxClient::new(noko_httpx::ClientOptions::default())
            } else {
                noko_pkg::search::registry_http_client()
            };
            let mut discovery =
                noko_pkg::search::RegistryDiscovery::new(&ctx.cwd, &ctx.home, &client);
            if let Some(origin) = test_origin {
                let origin = url::Url::parse(&origin).map_err(|e| e.to_string())?;
                let loopback = match origin.host() {
                    Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
                    Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
                    _ => false,
                };
                if origin.scheme() != "http" || !loopback {
                    return Err("test registry origin must be loopback HTTP".into());
                }
                discovery = discovery
                    .with_raw_origin(origin)
                    .map_err(|e| e.to_string())?;
            }
            let selection = noko_pkg::registries::RegistrySelection {
                registry: self.registry.clone(),
                ..Default::default()
            };
            let filter = noko_pkg::search::SearchFilter {
                query: self.operand.clone(),
                ..Default::default()
            };
            let records = discovery
                .discover(
                    noko_pkg::search::DiscoveryCommand::List,
                    &selection,
                    &filter,
                    self.refresh,
                    cancel,
                )
                .await
                .map_err(|e| e.to_string())?;
            for record in records {
                ids.extend(
                    record
                        .package
                        .workflow_ids
                        .into_iter()
                        .filter(|id| id.contains(query)),
                );
            }
        }
        if self.output == "json" {
            println!("{}", serde_json::json!({"nodes": ids}));
        } else {
            if self.output == "table" {
                println!("{:<40} TYPE", "ACTION ID");
            }
            for id in ids {
                if self.output == "table" {
                    println!("{id:<40} action");
                } else {
                    println!("{id}");
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn node_run_rejects_removed_path_flags() {
        for argv in [
            vec!["run", "x", "--session-store", "/tmp/s"],
            vec!["run", "x", "--artifact-root", "/tmp/a"],
        ] {
            let argv: Vec<String> = argv.into_iter().map(String::from).collect();
            assert!(
                matches!(parse(TopLevel::Node, &argv), Err(UsageError(_))),
                "expected UsageError for {argv:?}"
            );
        }
    }
}
