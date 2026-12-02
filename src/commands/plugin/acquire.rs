use super::{admission, exec::CliError};
use crate::composition::Composition;
use chrono::Utc;
use noko_fsafe::{OwnerCheck, PrivateDirOptions, ensure_private_dir, read_private, write_private};
use noko_plugin::{
    lifecycle::{CatalogInstall, PluginLifecycle},
    manifest::PluginId,
    registry::{ManifestDigest, PluginStore},
};
use std::collections::BTreeMap;
use std::path::Path;
use tokio_util::sync::CancellationToken;
pub(crate) async fn download(
    ctx: &Composition,
    work: &Path,
    args: &[String],
    cancel: CancellationToken,
) -> Result<i32, CliError> {
    download_scoped(ctx, work, args, cancel, false).await
}

/// Shared signed-catalog acquisition for CLI entry points.
pub(crate) async fn download_scoped(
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
        let trust = noko_pkg::plugin_release::CatalogTrust {
            registry_id: config.registry_id.clone(),
            keys: config.keys,
            min_serial: *serials.get(&config.registry_id).unwrap_or(&0),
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
        let store = PluginStore::create(root).map_err(|e| e.to_string())?;
        let admission = admission()?;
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
        let mut serials = read_serials(ctx)?;
        serials.insert(release.registry_id().to_owned(), release.catalog_serial());
        let serial_root = ctx.home.join(".noko/plugins");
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
