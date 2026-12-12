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
    Policy(noko_adapter::workflow_plugin::pinned_policy::PinnedLaunchError),
}
impl From<noko_adapter::workflow_plugin::pinned_policy::PinnedLaunchError> for CliError {
    fn from(value: noko_adapter::workflow_plugin::pinned_policy::PinnedLaunchError) -> Self {
        Self::Policy(value)
    }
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
    let mut unsandboxed = false;
    let mut grant_cwd = None;
    while let Some(arg) = iter.next() {
        if arg == "--sandbox" {
            unsandboxed = iter
                .next()
                .is_some_and(|value| matches!(value.as_str(), "off" | "false"));
        } else if arg == "--grant-cwd" {
            grant_cwd = iter.next().map(String::as_str);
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
    let admission = admission(ctx)?;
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
    let cwd = match grant_cwd {
        Some("write") => Some(noko_plugin::launcher::CommandCwdGrant {
            path: grantable_cwd(&ctx.cwd, &ctx.home, &ctx.executable)?,
            writable: true,
        }),
        Some("read") => Some(noko_plugin::launcher::CommandCwdGrant {
            path: grantable_cwd(&ctx.cwd, &ctx.home, &ctx.executable)?,
            writable: false,
        }),
        Some(_) => return Err(CliError::Usage("invalid cwd grant".into())),
        None => None,
    };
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
            let min_serial = *serials.get(&config.registry_id).unwrap_or(&0);
            let trust = if config.registry_id == noko_pkg::trust_root::OFFICIAL_REGISTRY_ID {
                let mut trust = noko_pkg::trust_root::official_trust();
                trust.min_serial = trust.min_serial.max(min_serial);
                trust
            } else {
                noko_pkg::plugin_release::CatalogTrust {
                    registry_id: config.registry_id.clone(),
                    keys: config.keys,
                    min_serial,
                }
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
    let _transaction = if unsandboxed {
        Some(super::acquire::transaction_lock(&roots[0])?)
    } else {
        None
    };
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
    if unsandboxed {
        require_unsandboxed_approval(ctx, &roots[0], &resolved)?;
        return Err("approved unsandboxed execution is not supported by the launcher".into());
    }
    drop(_transaction);
    let host = noko_plugin::launcher::PluginLaunchHost {
        app_root: ctx.app_root.clone(),
        owner_home: ctx.home.clone(),
        worker_executable: ctx.executable.clone(),
        api_url: None,
        build_runtime_parent: None,
        build_tools: std::collections::BTreeMap::new(),
    };
    let registry = noko_plugin::invocation::PluginInvocationRegistry::new();
    noko_fsafe::ensure_private_dir(&ctx.app_root, &Default::default())
        .map_err(|error| error.to_string())?;
    let policy = super::launch_policy::PinnedLaunchPolicy::new(
        &ctx.app_root,
        &refs,
        resolved.plugin_id(),
        resolved.pinned_executable(),
        super::launch_policy::required_tier(
            &resolved.command().host_scopes,
            resolved.command().cwd_access == Some(noko_plugin::manifest::CommandCwdAccess::Write),
        )?,
    )?;
    let authorize = |path: &std::path::Path| {
        policy
            .authorize(path)
            .map(|permit| Box::new(permit) as Box<dyn Send>)
            .map_err(|_| noko_plugin::launcher::PluginLaunchError::GrantDenied)
    };
    let launcher =
        noko_plugin::launcher::PluginLauncher::new(&registry, &refs, &admission, &host, &authorize);
    let stream_input =
        resolved.command().stdin == Some(noko_plugin::manifest::CommandStdin::Stream);
    if resolved.command().stdin == Some(noko_plugin::manifest::CommandStdin::Tty) {
        return Err("plugin command tty mode is not supported".into());
    }
    let mut stdin = Vec::new();
    if !stream_input && !std::io::stdin().is_terminal() {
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
        stdin_stream: stream_input
            .then(|| Box::new(tokio::io::stdin()) as Box<dyn tokio::io::AsyncRead + Unpin + Send>),
        output: Some(output),
        cwd,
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

fn grantable_cwd(
    cwd: &std::path::Path,
    home: &std::path::Path,
    executable: &std::path::Path,
) -> Result<std::path::PathBuf, CliError> {
    let cwd = cwd.canonicalize().map_err(|e| e.to_string())?;
    let home = home.canonicalize().map_err(|e| e.to_string())?;
    if cwd.parent().is_none() || cwd == home {
        return Err(format!("grant_denied: protected cwd {}", cwd.display()).into());
    }
    let components = cwd.components().collect::<Vec<_>>();
    if components
        .windows(2)
        .any(|pair| pair[0].as_os_str() == ".noko" && pair[1].as_os_str() == "plugins")
    {
        return Err(format!("grant_denied: protected cwd {}", cwd.display()).into());
    }
    let mut protected = vec![
        home.join(".noko/plugins"),
        "/usr/bin".into(),
        "/bin".into(),
        "/usr/sbin".into(),
        "/sbin".into(),
    ];
    let project_plugins = cwd.join(".noko/plugins");
    if project_plugins.exists() {
        protected.push(project_plugins);
    }
    if let Some(parent) = executable.parent() {
        protected.push(parent.to_owned());
    }
    if let Some(path) = protected.into_iter().find_map(|path| {
        let path = path.canonicalize().unwrap_or(path);
        (cwd.starts_with(&path) || path.starts_with(&cwd)).then_some(path)
    }) {
        return Err(format!(
            "grant_denied: protected cwd; protected path {}",
            path.display()
        )
        .into());
    }
    Ok(cwd)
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

fn require_unsandboxed_approval(
    ctx: &Composition,
    root: &std::path::Path,
    resolved: &noko_plugin::resolution::ResolvedCommand,
) -> Result<(), CliError> {
    resolved
        .require_current()
        .map_err(|_| "installed release changed since verification")?;
    require_approval_for_installation(
        &ctx.config_location().path,
        root,
        resolved.plugin_id(),
        resolved.pinned_executable(),
    )
}

fn require_approval_for_installation(
    config_path: &std::path::Path,
    root: &std::path::Path,
    plugin: &noko_plugin::manifest::PluginId,
    executable: &std::path::Path,
) -> Result<(), CliError> {
    use noko_plugin::approval::{self, ApprovalKind};
    use noko_plugin::registry::PluginSource;
    let missing = || format!("unsandboxed execution requires approval for {plugin}");
    let store = PluginStore::open(root).map_err(|_| missing())?;
    let snapshot = store.read().map_err(|e| e.to_string())?;
    let record = snapshot.get(plugin).ok_or_else(missing)?;
    if record.source_kind() != PluginSource::Installed
        || !executable.starts_with(record.root_path())
    {
        return Err(missing().into());
    }
    let path = root
        .join("verified-releases")
        .join(format!("{plugin}.json"));
    let verified = approval::read_verified_installation(&path).map_err(|_| missing())?;
    let release = &verified.release_id;
    let named_missing = || {
        format!(
            "unsandboxed execution requires approval for {}@{}+sha256:{}",
            release.plugin, release.version, release.artifact_sha256
        )
    };
    if verified.record != *record
        || release.plugin != plugin.as_str()
        || verified.signature_sha256.len() != 64
        || !verified
            .signature_sha256
            .bytes()
            .all(|byte| byte.is_ascii_hexdigit())
    {
        return Err("installed release changed since verification".into());
    }
    let digest = approval::installed_dir_digest(record.root_path())
        .map_err(|_| "installed release changed since verification")?;
    if digest != verified.installed_dir_digest
        || store.read().map_err(|e| e.to_string())?.get(plugin) != Some(record)
    {
        return Err("installed release changed since verification".into());
    }
    let receipts = approval::read_receipts(config_path, &ApprovalKind::Unsandboxed)?;
    if !receipts.iter().any(|receipt| {
        receipt.matches_installation(Some(release), &digest, &ApprovalKind::Unsandboxed)
    }) {
        return Err(named_missing().into());
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod approval_tests {
    use super::{CliError, grantable_cwd, require_approval_for_installation};
    use chrono::{Duration, Utc};
    use noko_plugin::{
        approval::{self, ApprovalKind, ApprovalReceipt, ReleaseId, VerifiedInstallation},
        manifest::PluginId,
        registry::{ManifestDigest, PluginRecord, PluginStore},
    };
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn cwd_grant_rejects_home_root_and_plugin_storage() {
        let home = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        let protected = project.path().join(".noko/plugins/fixture");
        std::fs::create_dir_all(&protected).unwrap();
        let executable = home.path().join("bin/noko");
        let error = grantable_cwd(home.path(), home.path(), &executable).unwrap_err();
        let CliError::Failure(message) = error else {
            panic!("expected grant denial");
        };
        assert!(message.contains(&home.path().canonicalize().unwrap().display().to_string()));
        assert!(grantable_cwd(std::path::Path::new("/"), home.path(), &executable).is_err());
        assert!(grantable_cwd(&protected, home.path(), &executable).is_err());
        assert!(grantable_cwd(project.path(), home.path(), &executable).is_err());
        let safe = tempfile::tempdir().unwrap();
        assert!(grantable_cwd(safe.path(), home.path(), &executable).is_ok());
    }

    #[test]
    fn unsandboxed_approval_requires_current_verified_installation() {
        let home = tempfile::tempdir().unwrap();
        let home_path = home.path().canonicalize().unwrap();
        let root = home_path.join(".noko/plugins");
        let store = PluginStore::create(&root).unwrap();
        let plugin = PluginId::parse("fixture").unwrap();
        let installed = store.paths(&plugin).installed;
        std::fs::create_dir(&installed).unwrap();
        std::fs::set_permissions(&installed, std::fs::Permissions::from_mode(0o700)).unwrap();
        let executable = installed.join("plugin");
        std::fs::write(&executable, b"verified").unwrap();
        let now = Utc::now();
        let manifest_digest = ManifestDigest::of(b"manifest");
        let record = PluginRecord::installed(
            plugin.clone(),
            &root,
            "https://example.invalid/fixture.nokopkg".parse().unwrap(),
            now,
            manifest_digest,
        )
        .unwrap();
        store
            .update(|snapshot| snapshot.insert(record.clone()))
            .unwrap();
        let release = ReleaseId {
            registry: "custom".into(),
            plugin: "fixture".into(),
            version: "1.0.0".into(),
            target: "any".into(),
            artifact_sha256: "a".repeat(64),
        };
        let release_text = format!("fixture@1.0.0+sha256:{}", "a".repeat(64));
        let digest = approval::installed_dir_digest(&installed).unwrap();
        approval::write_verified_installation(
            &root.join("verified-releases/fixture.json"),
            &VerifiedInstallation {
                release_id: release.clone(),
                signature_sha256: "b".repeat(64),
                installed_dir_digest: digest.clone(),
                record,
            },
        )
        .unwrap();
        let config = home_path.join(".config/noko/config.toml");
        let check = || require_approval_for_installation(&config, &root, &plugin, &executable);
        let error = |result: Result<(), CliError>| match result.unwrap_err() {
            CliError::Failure(message) => message,
            other => panic!("unexpected error: {other:?}"),
        };
        let missing = format!("unsandboxed execution requires approval for {release_text}");
        assert_eq!(error(check()), missing);
        let receipt = ApprovalReceipt {
            release_id: release,
            installed_dir_digest: digest,
            approved_at: now,
            kind: ApprovalKind::Unsandboxed,
            egress_hosts: Vec::new(),
        };
        approval::write_receipt(
            &config,
            &ApprovalKind::Unsandboxed,
            &release_text,
            Some(receipt.clone()),
        )
        .unwrap();
        assert!(check().is_ok());
        approval::write_receipt(&config, &ApprovalKind::Unsandboxed, &release_text, None).unwrap();
        assert_eq!(error(check()), missing);
        approval::write_receipt(
            &config,
            &ApprovalKind::Unsandboxed,
            &release_text,
            Some(receipt),
        )
        .unwrap();
        std::fs::write(&executable, b"modified").unwrap();
        assert_eq!(
            error(check()),
            "installed release changed since verification"
        );
        std::fs::write(&executable, b"verified").unwrap();
        store
            .update(|snapshot| {
                snapshot.get_mut(&plugin).unwrap().refresh_installed(
                    "https://example.invalid/other.nokopkg".parse().unwrap(),
                    manifest_digest,
                    now + Duration::seconds(1),
                )
            })
            .unwrap();
        assert_eq!(
            error(check()),
            "installed release changed since verification"
        );
    }
}
