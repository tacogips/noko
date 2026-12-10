//! Confined execution of registered workflow actions.
use std::{
    collections::BTreeMap,
    io::{IsTerminal, Read, Write},
    path::Path,
    time::Duration,
};

use noko_plugin::{
    launcher::{PluginLaunchHost, PluginLaunchOptions, PluginLauncher},
    lifecycle::PluginLifecycle,
    manifest::PluginId,
    registry::PluginStore,
    resolution::{PluginResolver, ResolvedWorkflowAction},
};
use tokio_util::sync::CancellationToken;

use super::admission;
use crate::composition::Composition;

pub(super) async fn run(
    ctx: &Composition,
    work: &Path,
    args: &[String],
    cancel: CancellationToken,
) -> Result<i32, super::exec::CliError> {
    let plugin =
        PluginId::parse(&args[0]).map_err(|e| super::exec::CliError::Usage(e.to_string()))?;
    let name = &args[1];
    let trailing = &args[2..];
    let separator = trailing.iter().position(|arg| arg == "--");
    let options = &trailing[..separator.unwrap_or(trailing.len())];
    let offline = options.iter().any(|arg| arg == "--offline");
    let roots = distinct_store_roots([ctx.home.join(".noko/plugins"), work.join(".noko/plugins")]);
    let mut stores = roots
        .iter()
        .filter(|root| super::store_exists(root))
        .map(|root| PluginStore::open(root).map_err(|e| e.to_string()))
        .collect::<Result<Vec<_>, _>>()?;
    let registered = stores.iter().try_fold(false, |found, store| {
        store
            .read()
            .map(|snapshot| found || snapshot.get(&plugin).is_some())
            .map_err(|e| e.to_string())
    })?;
    if !registered {
        if !super::config::auto_install(ctx, work, offline)? {
            return Err(super::exec::CliError::Usage(
                "plugin action not found".into(),
            ));
        }
        let Some(config) = super::config::catalog_trust(ctx, work)? else {
            return Err(super::exec::CliError::Usage(
                "plugin action not found".into(),
            ));
        };
        let root = ctx.home.join(".noko/plugins");
        if super::store_exists(&root)
            && PluginStore::open(&root)
                .map_err(|e| e.to_string())?
                .auto_install_suppressed(&plugin)
                .unwrap_or(true)
        {
            return Err("plugin auto-install is suppressed".into());
        }
        let catalog = noko_pkg::plugin_catalog::PluginCatalog::new(&config.url)?;
        let index = catalog.index(&cancel).await?;
        let serials = super::acquire::read_serials(ctx)?;
        let trust = noko_pkg::plugin_release::CatalogTrust {
            registry_id: config.registry_id.clone(),
            keys: config.keys,
            min_serial: *serials.get(&config.registry_id).unwrap_or(&0),
        };
        let release = noko_pkg::plugin_release::verify_release(&index, &plugin.to_string(), &trust)
            .map_err(|e| e.to_string())?;
        let manifest = super::acquire::decode_release(&release)?;
        let action = manifest
            .actions()
            .iter()
            .find(|action| action.name == *name)
            .ok_or_else(|| super::exec::CliError::Usage("plugin action not found".into()))?;
        if !action.host_scopes.is_empty() {
            return Err("plugin action requires host scopes".into());
        }
        if !manifest.build().is_empty()
            || !manifest.events().is_empty()
            || !manifest.startup().is_empty()
        {
            return Err(format!("run noko plugin download {plugin}").into());
        }
        super::acquire::install_release(ctx, &catalog, &index, &release, &cancel).await?;
        stores = roots
            .iter()
            .filter(|root| super::store_exists(root))
            .map(|root| PluginStore::open(root).map_err(|e| e.to_string()))
            .collect::<Result<Vec<_>, _>>()?;
    }
    let admission = admission(ctx)?;
    let mut workflow = None;
    for store in &stores {
        let snapshot = store.read().map_err(|e| e.to_string())?;
        let Some(record) = snapshot.get(&plugin) else {
            continue;
        };
        if !record.enabled() {
            return Err("plugin is disabled".into());
        }
        let admitted = PluginLifecycle::new(store, &admission)
            .admit_enabled(&plugin)
            .map_err(|e| e.to_string())?;
        let action = admitted
            .manifest()
            .actions()
            .iter()
            .find(|action| action.name == *name)
            .ok_or_else(|| super::exec::CliError::Usage("plugin action not found".into()))?;
        let id = action
            .workflow_ids
            .first()
            .ok_or("action has no workflow binding")?;
        if workflow.replace(id.clone()).is_some() {
            return Err("ambiguous plugin action".into());
        }
    }
    let workflow =
        workflow.ok_or_else(|| super::exec::CliError::Usage("plugin action not found".into()))?;
    let refs = stores.iter().collect::<Vec<_>>();
    let resolver = PluginResolver::new(&refs, &admission);
    let ResolvedWorkflowAction::External(resolved) = resolver
        .resolve_manifest_action(&workflow)
        .map_err(super::exec::classify)?
    else {
        return Err("plugin action is not an external action".into());
    };
    if resolved.plugin_id() != &plugin || resolved.action_name() != name {
        return Err("plugin action binding mismatch".into());
    }
    let listener =
        crate::composition::serve::standalone::PluginListener::start(ctx, work, None).await?;
    let host = PluginLaunchHost {
        app_root: ctx.app_root.clone(),
        owner_home: ctx.home.clone(),
        worker_executable: ctx.executable.clone(),
        api_url: Some(listener.api_url.clone()),
        build_runtime_parent: None,
        build_tools: BTreeMap::new(),
    };
    let registry = &listener.registry;
    noko_fsafe::ensure_private_dir(&ctx.app_root, &Default::default())
        .map_err(|error| error.to_string())?;
    let policy = super::launch_policy::PinnedLaunchPolicy::new(
        &ctx.app_root,
        &refs,
        resolved.plugin_id(),
        resolved.pinned_executable(),
        super::launch_policy::required_tier(resolved.declared_host_scopes(), false)?,
    )?;
    let authorize = |path: &std::path::Path| {
        policy
            .authorize(path)
            .map(|permit| Box::new(permit) as Box<dyn Send>)
            .map_err(|_| noko_plugin::launcher::PluginLaunchError::GrantDenied)
    };
    let launcher = PluginLauncher::new(registry, &refs, &admission, &host, &authorize);
    let mut argv = options
        .iter()
        .filter(|arg| arg.as_str() != "--offline")
        .cloned()
        .collect::<Vec<_>>();
    if let Some(index) = separator {
        argv.extend_from_slice(&trailing[index + 1..]);
    }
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
    let mut options = PluginLaunchOptions::isolated(Duration::from_secs(3600));
    options.arguments = &argv;
    options.caller_ceiling =
        noko_plugin::invocation::ScopeSet::new(resolved.declared_host_scopes().iter().cloned())
            .map_err(|e| e.to_string())?;
    let version = resolved.version();
    let digest = resolved.manifest_digest();
    let authorized = noko_plugin::launcher::AuthorizedAction {
        workflow: resolved.workflow_id(),
        plugin: &plugin,
        action: name,
        version: &version,
        manifest_digest: &digest,
        executable: resolved.pinned_executable(),
        resolved: &resolved,
    };
    let result = launcher
        .run_authorized_action_with_stdin(&authorized, options, &stdin, cancel)
        .await
        .map_err(|e| e.to_string())?;
    std::io::stdout()
        .write_all(&result.stdout)
        .map_err(|e| e.to_string())?;
    std::io::stderr()
        .write_all(&result.stderr)
        .map_err(|e| e.to_string())?;
    if result.signaled {
        return Err("plugin action terminated by signal".into());
    }
    Ok(result.exit_code)
}

/// Drops store roots that resolve to the same canonical path so a working
/// directory equal to HOME does not count one plugin store twice.
fn distinct_store_roots<const N: usize>(roots: [std::path::PathBuf; N]) -> Vec<std::path::PathBuf> {
    let mut seen = Vec::new();
    let mut out = Vec::new();
    for root in roots {
        let key = root.canonicalize().unwrap_or_else(|_| root.clone());
        if !seen.contains(&key) {
            seen.push(key);
            out.push(root);
        }
    }
    out
}

#[cfg(test)]
mod distinct_roots_tests {
    use super::distinct_store_roots;

    #[test]
    fn work_equal_to_home_yields_one_store_root() {
        let home = tempfile::tempdir().unwrap();
        let home = home.path().canonicalize().unwrap();
        std::fs::create_dir_all(home.join(".noko/plugins")).unwrap();
        let roots =
            distinct_store_roots([home.join(".noko/plugins"), home.join("./.noko/plugins")]);
        assert_eq!(roots.len(), 1);
        let other = tempfile::tempdir().unwrap();
        let both = distinct_store_roots([
            home.join(".noko/plugins"),
            other.path().join(".noko/plugins"),
        ]);
        assert_eq!(both.len(), 2);
    }
}
