use super::{admission, config};
use crate::composition::Composition;
use noko_plugin::resolution::{AvailableCommandPackage, PluginResolutionError, ResolvedExecTarget};
use noko_plugin::{lifecycle::PluginLifecycle, registry::PluginStore, resolution::PluginResolver};
use std::io::{IsTerminal, Read, Write};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;
#[derive(Debug)]
pub(super) enum CliError {
    Usage(String),
    Failure(String),
}
impl From<String> for CliError {
    fn from(value: String) -> Self {
        Self::Failure(value)
    }
}
impl From<&str> for CliError {
    fn from(value: &str) -> Self {
        Self::Failure(value.to_owned())
    }
}
pub(super) async fn run(
    this: &super::PluginCommand,
    ctx: &Composition,
    cancel: CancellationToken,
) -> Result<i32, CliError> {
    let work = this.working_dir.as_deref().unwrap_or(&ctx.cwd);
    let separator = this.args.iter().position(|arg| arg == "--");
    let options = &this.args[..separator.unwrap_or(this.args.len())];
    let mut iter = options.iter();
    let mut name = None;
    while let Some(arg) = iter.next() {
        if arg == "--sandbox" {
            iter.next();
        } else if !arg.starts_with('-') {
            name = Some(arg);
        }
    }
    let denials = config::denials(ctx, work)?;
    if name.is_some_and(|name| denials.iter().any(|rule| rule == name)) {
        return Err("plugin command denied by policy".into());
    }
    let roots = [ctx.home.join(".noko/plugins"), work.join(".noko/plugins")];
    let stores = roots
        .iter()
        .filter(|root| super::store_exists(root))
        .map(|root| PluginStore::open(root).map_err(|e| e.to_string()))
        .collect::<Result<Vec<_>, _>>()?;
    let admission = admission()?;
    if options.iter().any(|arg| arg == "--list") {
        let mut names = std::collections::BTreeSet::new();
        for store in &stores {
            for record in store
                .read()
                .map_err(|e| e.to_string())?
                .records()
                .filter(|record| record.enabled())
            {
                let plugin =
                    match PluginLifecycle::new(store, &admission).admit_enabled(record.id()) {
                        Ok(plugin) => plugin,
                        Err(error) => {
                            eprintln!("skipping plugin {}: {error}", record.id());
                            continue;
                        }
                    };
                names.extend(
                    plugin
                        .manifest()
                        .commands()
                        .iter()
                        .map(|command| command.name.clone()),
                );
            }
        }
        for name in names {
            println!("{name}");
        }
        return Ok(0);
    }
    let name = name.ok_or_else(|| CliError::Usage("missing command".into()))?;
    let argv = separator.map_or(&[][..], |index| &this.args[index + 1..]);
    let refs = stores.iter().collect::<Vec<_>>();
    let resolver = PluginResolver::new(&refs, &admission);
    let signed = match resolver.resolve_command(name) {
        Ok(_) => None,
        Err(PluginResolutionError::NotFound) => {
            if !config::auto_install(ctx, work, options.iter().any(|arg| arg == "--offline"))? {
                return Err(CliError::Usage("plugin command not found".into()));
            }
            let Some(config) = config::catalog_trust(ctx, work)? else {
                return Err(CliError::Usage("plugin command not found".into()));
            };
            let catalog = noko_pkg::plugin_catalog::PluginCatalog::new(&config.url)?;
            let index = catalog.index(&cancel).await?;
            let serials = super::acquire::read_serials(ctx)?;
            let trust = noko_pkg::plugin_release::CatalogTrust {
                registry_id: config.registry_id.clone(),
                keys: config.keys,
                min_serial: *serials.get(&config.registry_id).unwrap_or(&0),
            };
            let releases =
                noko_pkg::plugin_release::verify_all(&index, &trust).map_err(|e| e.to_string())?;
            let manifests = releases
                .iter()
                .filter_map(|release| {
                    super::acquire::decode_release(release)
                        .ok()
                        .map(|manifest| (release, manifest))
                })
                .filter(|(_, manifest)| manifest.supports_commands())
                .collect::<Vec<_>>();
            let store = PluginStore::create(&roots[0]).map_err(|e| e.to_string())?;
            let mut all_refs = refs.clone();
            if !roots[0].exists() || !refs.iter().any(|existing| existing.path() == store.path()) {
                all_refs.push(&store);
            }
            let available = manifests
                .iter()
                .map(|(_, manifest)| AvailableCommandPackage {
                    store: &store,
                    manifest,
                    auto_install_suppressed: store
                        .auto_install_suppressed(manifest.id())
                        .unwrap_or(true),
                })
                .collect::<Vec<_>>();
            let selected = PluginResolver::new(&all_refs, &admission)
                .resolve_command_with_available(name, &available)
                .map_err(classify)?;
            let ResolvedExecTarget::Available { package, command } = selected else {
                return Err("unexpected installed command".into());
            };
            let mut final_args = command.args.clone();
            final_args.extend_from_slice(argv);
            if !noko_plugin::manifest::command_allowed(command, &final_args, &denials) {
                return Err("plugin command denied by policy".into());
            }
            if !command.host_scopes.is_empty() {
                return Err("plugin command requires host scopes".into());
            }
            if !package.manifest.build().is_empty()
                || !package.manifest.events().is_empty()
                || !package.manifest.startup().is_empty()
            {
                return Err(format!("run noko plugin download {}", package.manifest.id()).into());
            }
            let release = manifests
                .iter()
                .find(|(_, manifest)| manifest.id() == package.manifest.id())
                .map(|(release, _)| *release)
                .ok_or("release not found")?;
            let signed = command.clone();
            super::acquire::install_release(ctx, &catalog, &index, release, &cancel).await?;
            Some(signed)
        }
        Err(error) => return Err(classify(error)),
    };
    let stores = roots
        .iter()
        .filter(|root| super::store_exists(root))
        .map(|root| PluginStore::open(root).map_err(|e| e.to_string()))
        .collect::<Result<Vec<_>, _>>()?;
    let refs = stores.iter().collect::<Vec<_>>();
    let resolved = PluginResolver::new(&refs, &admission)
        .resolve_command(name)
        .map_err(classify)?;
    if signed
        .as_ref()
        .is_some_and(|command| command != resolved.command())
    {
        return Err("installed command differs from signed command".into());
    }
    let mut final_argv = resolved.command().args.clone();
    final_argv.extend_from_slice(argv);
    if !noko_plugin::manifest::command_allowed(resolved.command(), &final_argv, &denials) {
        return Err("plugin command denied by policy".into());
    }
    let host = noko_plugin::launcher::PluginLaunchHost {
        app_root: ctx.app_root.clone(),
        owner_home: ctx.home.clone(),
        worker_executable: ctx.executable.clone(),
        api_url: None,
        build_runtime_parent: None,
        build_tools: std::collections::BTreeMap::new(),
    };
    let registry = noko_plugin::invocation::PluginInvocationRegistry::new();
    let launcher = noko_plugin::launcher::PluginLauncher::new(&registry, &refs, &admission, &host);
    let mut stdin = Vec::new();
    if !std::io::stdin().is_terminal() {
        std::io::stdin()
            .take(8 * 1024 * 1024 + 1)
            .read_to_end(&mut stdin)
            .map_err(|e| e.to_string())?;
        if stdin.len() > 8 * 1024 * 1024 {
            return Err("plugin stdin exceeds 8 MiB".into());
        }
    }
    let output = Arc::new(|kind, bytes: &[u8]| match kind {
        noko_procrun::StreamKind::Stdout => {
            let mut out = std::io::stdout().lock();
            let _ = out.write_all(bytes).and_then(|()| out.flush());
        }
        noko_procrun::StreamKind::Stderr => {
            let mut out = std::io::stderr().lock();
            let _ = out.write_all(bytes).and_then(|()| out.flush());
        }
    });
    let options = noko_plugin::launcher::CommandLaunchOptions {
        arguments: argv,
        timeout: std::time::Duration::from_secs(3600),
        stdin,
        output: Some(output),
    };
    let result = launcher
        .run_cli_command(&resolved, options, cancel)
        .await
        .map_err(|e| e.to_string())?;
    if result.signaled {
        return Err("plugin command terminated by signal".into());
    }
    Ok(result.exit_code)
}

pub(super) fn classify(error: PluginResolutionError) -> CliError {
    match error {
        PluginResolutionError::InvalidIdentifier
        | PluginResolutionError::ExcludedIdentifier
        | PluginResolutionError::NotFound
        | PluginResolutionError::CommandNotSupported => CliError::Usage(error.to_string()),
        _ => CliError::Failure(error.to_string()),
    }
}
