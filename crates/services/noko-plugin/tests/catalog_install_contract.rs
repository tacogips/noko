#![cfg(unix)]

use chrono::{DateTime, Utc};
use noko_plugin::{
    lifecycle::{CatalogInstall, InstallOptions, LifecycleError, PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, Platform, PluginId},
    registry::{ManifestDigest, PluginStore},
};
use semver::Version;
use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf};
use url::Url;

const MANIFEST: &str = r#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[actions]]
name = "inspect"
executable = "bin/inspect"
workflow_ids = ["noko/fixture-inspect"]
"#;
const BUILD: &str = "\n[[build]]\ncommand = \"cargo\"\nargs = [\"build\"]\ntimeout_seconds = 5\n";

struct Fixture {
    _temp: tempfile::TempDir,
    store: PluginStore,
    admission: PluginAdmission,
    source: PathBuf,
}
impl Fixture {
    fn new(manifest: &str) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let source = base.join("source");
        fs::create_dir_all(source.join("bin")).unwrap();
        fs::write(source.join(MANIFEST_FILE), manifest).unwrap();
        fs::write(source.join("bin/inspect"), b"fixture").unwrap();
        fs::set_permissions(
            source.join("bin/inspect"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        Self {
            store: PluginStore::create(&base.join("plugins")).unwrap(),
            admission: PluginAdmission::new(
                Platform::LinuxX64,
                Version::parse("1.0.0").unwrap(),
                None,
            )
            .unwrap(),
            source,
            _temp: temp,
        }
    }
    fn lifecycle(&self) -> PluginLifecycle<'_> {
        PluginLifecycle::new(&self.store, &self.admission)
    }
    fn install(
        &self,
        digest: ManifestDigest,
    ) -> Result<noko_plugin::registry::PluginRecord, LifecycleError> {
        self.lifecycle().install_catalog(
            &self.source,
            CatalogInstall {
                source_uri: &Url::parse("https://example.invalid/archive.nokopkg").unwrap(),
                expected_manifest_digest: digest,
            },
            time(),
        )
    }
}
fn id() -> PluginId {
    PluginId::parse("fixture").unwrap()
}
fn time() -> DateTime<Utc> {
    "2025-01-02T03:04:05Z".parse().unwrap()
}
fn digest() -> ManifestDigest {
    ManifestDigest::of(MANIFEST.as_bytes())
}

#[test]
fn catalog_install_records_source_and_clears_suppression() {
    let f = Fixture::new(MANIFEST);
    f.store.suppress_auto_install(&id()).unwrap();
    let record = f.install(digest()).unwrap();
    assert_eq!(
        record.source_uri().as_str(),
        "https://example.invalid/archive.nokopkg"
    );
    assert!(record.enabled());
    assert!(!f.store.auto_install_suppressed(&id()).unwrap());
    assert!(matches!(
        f.install(digest()),
        Err(LifecycleError::AlreadyRegistered)
    ));
    f.lifecycle().uninstall(&id()).unwrap();
    assert!(f.store.auto_install_suppressed(&id()).unwrap());
}

#[test]
fn rejects_digest_mismatch_without_installing() {
    let f = Fixture::new(MANIFEST);
    assert!(f.install(ManifestDigest::of(b"wrong")).is_err());
    assert!(f.store.read().unwrap().get(&id()).is_none());
    assert!(!f.store.paths(&id()).installed.exists());
}

#[test]
fn rejects_builds_and_non_https() {
    let manifest = format!("{MANIFEST}{BUILD}");
    let f = Fixture::new(&manifest);
    assert!(f.install(ManifestDigest::of(manifest.as_bytes())).is_err());
    assert!(f.store.read().unwrap().get(&id()).is_none());
    let uri = Url::parse("http://example.invalid/archive").unwrap();
    assert!(matches!(
        f.lifecycle().install_catalog(
            &f.source,
            CatalogInstall {
                source_uri: &uri,
                expected_manifest_digest: digest()
            },
            time()
        ),
        Err(LifecycleError::InvalidSource)
    ));
}

#[test]
fn local_uninstall_does_not_suppress() {
    let f = Fixture::new(MANIFEST);
    f.lifecycle()
        .install_local(&f.source, time(), InstallOptions::default())
        .unwrap();
    f.lifecycle().uninstall(&id()).unwrap();
    assert!(!f.store.auto_install_suppressed(&id()).unwrap());
}

#[test]
fn malformed_suppression_is_an_error() {
    let f = Fixture::new(MANIFEST);
    let path = f.store.path().join("auto-install-suppressed.json");
    fs::write(&path, b"{broken").unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(f.store.auto_install_suppressed(&id()).is_err());
}

#[test]
fn suppression_failure_after_committed_uninstall_still_reports_success() {
    let f = Fixture::new(MANIFEST);
    f.install(digest()).unwrap();
    let path = f.store.path().join("auto-install-suppressed.json");
    fs::write(&path, b"{broken").unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
    let outcome = f.lifecycle().uninstall_with_outcome(&id()).unwrap();
    let warning = outcome.suppression_warning.expect("suppression warning");
    assert!(warning.contains(&id().to_string()));
    assert!(warning.contains("auto-install suppression could not be recorded"));
    assert!(f.store.read().unwrap().get(&id()).is_none());
}
