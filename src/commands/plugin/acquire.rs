use super::{admission, exec::CliError};
use crate::composition::Composition;
use chrono::Utc;
use noko_flock::{LockFile, LockMode};
use noko_fsafe::{OwnerCheck, PrivateDirOptions, ensure_private_dir, read_private, write_private};
use noko_plugin::{
    lifecycle::{CatalogInstall, PluginLifecycle},
    manifest::PluginId,
    registry::{ManifestDigest, PluginStore},
};
use std::collections::BTreeMap;
use std::path::Path;
use tokio_util::sync::CancellationToken;

/// Serialize catalog publication and release approvals across install scopes.
pub(super) fn transaction_lock(root: &Path) -> Result<LockFile, String> {
    ensure_private_dir(root, &PrivateDirOptions::default()).map_err(|e| e.to_string())?;
    let lock =
        LockFile::open(&root.join(".release-transaction.lock")).map_err(|e| e.to_string())?;
    lock.lock(LockMode::Exclusive).map_err(|e| e.to_string())?;
    Ok(lock)
}
pub(super) async fn download(
    ctx: &Composition,
    work: &Path,
    args: &[String],
    cancel: CancellationToken,
) -> Result<i32, CliError> {
    download_scoped(ctx, work, args, cancel, false).await
}

/// Shared signed-catalog acquisition for CLI entry points.
pub(super) async fn download_scoped(
    ctx: &Composition,
    work: &Path,
    args: &[String],
    cancel: CancellationToken,
    project: bool,
) -> Result<i32, CliError> {
    let id = args
        .iter()
        .find(|arg| !arg.starts_with('-'))
        .ok_or("missing plugin ID")?;
    let plugin = PluginId::parse(id).map_err(|e| CliError::Usage(e.to_string()))?;
    for root in [ctx.home.join(".noko/plugins"), work.join(".noko/plugins")] {
        if super::store_exists(&root)
            && PluginStore::open(&root)
                .map_err(|e| e.to_string())?
                .read()
                .map_err(|e| e.to_string())?
                .get(&plugin)
                .is_some()
        {
            return Err("plugin is already installed or linked".into());
        }
    }
    if let Some(config) = super::config::catalog_trust(ctx, work)? {
        let catalog = noko_pkg::plugin_catalog::PluginCatalog::new(&config.url)?;
        let index = catalog.index(&cancel).await?;
        let serials = read_serials(ctx)?;
        let min_serial = *serials.get(&config.registry_id).unwrap_or(&0);
        let trust = if config.registry_id == noko_pkg::trust_root::OFFICIAL_REGISTRY_ID {
            let mut anchor = noko_pkg::trust_root::official_trust();
            anchor.min_serial = anchor.min_serial.max(min_serial);
            anchor
        } else {
            noko_pkg::plugin_release::CatalogTrust {
                registry_id: config.registry_id.clone(),
                keys: config.keys,
                min_serial,
            }
        };
        let release = noko_pkg::plugin_release::verify_release(&index, id, &trust)
            .map_err(|e| e.to_string())?;
        let manifest = decode_release(&release)?;
        if !manifest.build().is_empty() {
            return Err("catalog plugin declares build hooks".into());
        }
        if args.iter().any(|arg| arg == "--dry-run") {
            let digest =
                noko_plugin::registry::ManifestDigest::of(release.manifest_toml().as_bytes());
            println!(
                "{}\t{}\t{}\tsha256:{}",
                id,
                release.version(),
                release.archive().archive_sha256,
                digest
            );
            return Ok(0);
        }
        let root = if project {
            work.join(".noko/plugins")
        } else {
            ctx.home.join(".noko/plugins")
        };
        install_release_at(ctx, &root, &catalog, &index, &release, &cancel).await?;
        return Ok(0);
    }
    if !args.iter().any(|arg| arg == "--dry-run") {
        return Err("plugin catalog endpoint is not configured".into());
    }
    let http = noko_pkg::search::registry_http_client();
    let discovery = noko_pkg::search::RegistryDiscovery::new(work, &ctx.home, &http);
    let entries = discovery
        .discover(
            noko_pkg::search::DiscoveryCommand::List,
            &noko_pkg::registries::RegistrySelection::default(),
            &noko_pkg::search::SearchFilter::default(),
            false,
            &cancel,
        )
        .await
        .map_err(|e| e.to_string())?;
    let package = entries
        .iter()
        .find(|entry| {
            entry.package.name == *id
                && matches!(
                    entry.package.kind,
                    noko_pkg::index::IndexKind::Plugin | noko_pkg::index::IndexKind::Combined
                )
        })
        .ok_or("plugin package not found in local registry")?;
    let digest = package
        .package
        .archive_sha256
        .as_deref()
        .ok_or("plugin package has no immutable archive digest")?;
    let hex = digest
        .strip_prefix("sha256:")
        .ok_or("invalid plugin archive metadata")?;
    if hex.len() != 64
        || !hex.bytes().all(|byte| byte.is_ascii_hexdigit())
        || package.package.archive_url.is_none()
    {
        return Err("invalid plugin archive metadata".into());
    }
    println!(
        "{}\t{}\t{}",
        package.registry_id, package.package.name, digest
    );
    Ok(0)
}

pub(super) fn read_serials(ctx: &Composition) -> Result<BTreeMap<String, u64>, CliError> {
    let path = ctx.home.join(".noko/plugins/catalog-serials.json");
    match std::fs::symlink_metadata(&path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(BTreeMap::new()),
        Err(error) => return Err(error.to_string().into()),
        Ok(_) => {}
    }
    let bytes = read_private(
        &path,
        1024 * 1024,
        &OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        },
    )
    .map_err(|e| e.to_string())?;
    serde_json::from_slice(&bytes).map_err(|e| e.to_string().into())
}

pub(super) fn decode_release(
    release: &noko_pkg::plugin_release::VerifiedPluginRelease,
) -> Result<noko_plugin::manifest::PluginManifest, CliError> {
    let manifest = noko_plugin::manifest::PluginManifest::parse(release.manifest_toml())
        .map_err(|e| e.to_string())?;
    if manifest.id().to_string() != release.plugin_id()
        || manifest.version().to_string() != release.version()
    {
        return Err("plugin release manifest identity mismatch".into());
    }
    validate_manifest(&manifest)?;
    Ok(manifest)
}

pub(super) fn validate_manifest(
    manifest: &noko_plugin::manifest::PluginManifest,
) -> Result<(), CliError> {
    let platform = match (std::env::consts::OS, std::env::consts::ARCH) {
        ("macos", "aarch64") => noko_plugin::manifest::Platform::DarwinArm64,
        ("macos", "x86_64") => noko_plugin::manifest::Platform::DarwinX64,
        ("linux", "aarch64") => noko_plugin::manifest::Platform::LinuxArm64,
        ("linux", "x86_64") => noko_plugin::manifest::Platform::LinuxX64,
        _ => return Err("unsupported platform".into()),
    };
    let version =
        semver::Version::parse(noko_buildinfo::build_info().version).map_err(|e| e.to_string())?;
    manifest
        .validate_for(platform, &version)
        .map_err(|e| e.to_string().into())
}

pub(super) async fn install_release(
    ctx: &Composition,
    catalog: &noko_pkg::plugin_catalog::PluginCatalog,
    index: &[u8],
    release: &noko_pkg::plugin_release::VerifiedPluginRelease,
    cancel: &CancellationToken,
) -> Result<(), CliError> {
    let root = ctx.home.join(".noko/plugins");
    install_release_at(ctx, &root, catalog, index, release, cancel).await
}

async fn install_release_at(
    ctx: &Composition,
    root: &Path,
    catalog: &noko_pkg::plugin_catalog::PluginCatalog,
    index: &[u8],
    release: &noko_pkg::plugin_release::VerifiedPluginRelease,
    cancel: &CancellationToken,
) -> Result<(), CliError> {
    let stage = ctx.home.join(".noko/plugin-staging");
    ensure_private_dir(&stage, &PrivateDirOptions::default()).map_err(|e| e.to_string())?;
    let result = async {
        let package = catalog
            .materialize_release(index, release, &stage, cancel)
            .await?;
        let source_digest = noko_plugin::approval::installed_content_digest(package.root())?;
        let serial_root = ctx.home.join(".noko/plugins");
        let _transaction = transaction_lock(&serial_root)?;
        let mut serials = read_serials(ctx)?;
        check_catalog_serial(&serials, release.registry_id(), release.catalog_serial())?;
        let store = PluginStore::create(root).map_err(|e| e.to_string())?;
        let admission = admission(ctx)?;
        PluginLifecycle::new(&store, &admission)
            .install_catalog(
                package.root(),
                CatalogInstall {
                    source_uri: &release.archive().archive_url,
                    expected_manifest_digest: ManifestDigest::of(
                        release.manifest_toml().as_bytes(),
                    ),
                },
                Utc::now(),
            )
            .map_err(|e| e.to_string())?;
        drop(package);
        if root == ctx.home.join(".noko/plugins") {
            let plugin = PluginId::parse(release.plugin_id()).map_err(|e| e.to_string())?;
            let snapshot = store.read().map_err(|e| e.to_string())?;
            let record = snapshot
                .get(&plugin)
                .ok_or("installed plugin record missing")?
                .clone();
            let installed_dir_digest =
                noko_plugin::approval::installed_dir_digest(record.root_path())?;
            if record.source_kind() != noko_plugin::registry::PluginSource::Installed
                || record.manifest_digest()
                    != ManifestDigest::of(release.manifest_toml().as_bytes())
                || record.source_uri().as_str() != release.archive().archive_url.as_str()
                || noko_plugin::approval::installed_content_digest(record.root_path())?
                    != source_digest
                || store.read().map_err(|e| e.to_string())?.get(&plugin) != Some(&record)
            {
                return Err("installed release changed during verification".into());
            }
            let signature_sha256 = release
                .signature_sha256()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect();
            let verified = noko_plugin::approval::VerifiedInstallation {
                release_id: noko_plugin::approval::ReleaseId {
                    registry: release.registry_id().to_owned(),
                    plugin: release.plugin_id().to_owned(),
                    version: release.version().to_owned(),
                    target: release.target().to_owned(),
                    artifact_sha256: release
                        .archive()
                        .archive_sha256
                        .trim_start_matches("sha256:")
                        .to_owned(),
                },
                signature_sha256,
                installed_dir_digest,
                record,
            };
            let sidecar = root
                .join("verified-releases")
                .join(format!("{}.json", plugin.as_str()));
            noko_plugin::approval::write_verified_installation(&sidecar, &verified)?;
        }
        serials.insert(release.registry_id().to_owned(), release.catalog_serial());
        ensure_private_dir(&serial_root, &PrivateDirOptions::default())
            .map_err(|e| e.to_string())?;
        write_private(
            &serial_root.join("catalog-serials.json"),
            &serde_json::to_vec(&serials).map_err(|e| e.to_string())?,
        )
        .map_err(|e| e.to_string())?;
        Ok::<(), CliError>(())
    }
    .await;
    match std::fs::remove_dir(&stage) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::DirectoryNotEmpty => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.to_string().into()),
    }
    result
}

fn check_catalog_serial(
    serials: &BTreeMap<String, u64>,
    registry: &str,
    serial: u64,
) -> Result<(), CliError> {
    if serial < serials.get(registry).copied().unwrap_or(0) {
        return Err("catalog serial is older than the last accepted serial".into());
    }
    Ok(())
}

/// Install a catalog release through the same verified acquisition path as the CLI.
pub(crate) async fn install_catalog_for_tui(
    home: &Path,
    app_root: &Path,
    id: &str,
    env: &noko_sandbox::EnvMap,
) -> Result<(), String> {
    let ctx = Composition {
        parity_overrides: Default::default(),
        env: env.clone(),
        home: home.to_owned(),
        cwd: app_root.to_owned(),
        app_root: app_root.to_owned(),
        executable: std::env::current_exe().map_err(|e| e.to_string())?,
    };
    if super::config::catalog_trust(&ctx, app_root)
        .map_err(catalog_error)?
        .is_none()
    {
        return Err("PLUGIN_INSTALL_SOURCE_UNAVAILABLE: plugin catalog is not configured".into());
    }
    download_scoped(
        &ctx,
        app_root,
        &[id.to_owned()],
        CancellationToken::new(),
        false,
    )
    .await
    .map_err(|error| {
        let message = catalog_error(error);
        if message == "release not found" {
            format!("PLUGIN_INSTALL_SOURCE_UNAVAILABLE: {message}")
        } else {
            message
        }
    })?;
    Ok(())
}

fn catalog_error(error: CliError) -> String {
    match error {
        CliError::Usage(message) | CliError::Failure(message) => message,
        CliError::Policy(error) => error.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn release_transaction_excludes_other_publishers() {
        let root = tempfile::tempdir().unwrap();
        let root_path = root.path().canonicalize().unwrap().join("private");
        let held = transaction_lock(&root_path).unwrap();
        let other = LockFile::open(&root_path.join(".release-transaction.lock")).unwrap();
        assert!(!other.try_lock(LockMode::Exclusive).unwrap());
        drop(held);
        assert!(other.try_lock(LockMode::Exclusive).unwrap());
    }

    #[test]
    fn catalog_serial_does_not_roll_back() {
        let serials = BTreeMap::from([("registry".to_owned(), 42)]);
        assert!(check_catalog_serial(&serials, "registry", 41).is_err());
        assert!(check_catalog_serial(&serials, "registry", 42).is_ok());
        assert!(check_catalog_serial(&serials, "registry", 43).is_ok());
        assert!(check_catalog_serial(&serials, "other", 1).is_ok());
    }
}
