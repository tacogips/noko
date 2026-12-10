#![cfg(unix)]

use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
};

use chrono::{DateTime, Utc};
use noko_fsafe::FsafeError;
use noko_plugin::{
    lifecycle::{LifecycleError, MAX_PLUGIN_MANIFEST_BYTES, PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, ManifestError, Platform, PluginId},
    registry::{ManifestDigest, PluginRecord, PluginSource, PluginStore},
};
use semver::Version;
use url::Url;

const FIXTURE: &str = r#"
id = "fixture"
name = "Fictional Plugin"
version = "1.2.3"
min_noko_version = "1.0.0"
platforms = ["linux-x64"]

[[build]]
command = "cargo"
args = ["build", "--release"]

[[actions]]
name = "read"
executable = "bin/fixture"
workflow_ids = ["noko/fixture-read", "riela/fixture-read"]
host_scopes = ["kv:read"]

[[events]]
name = "respond"
on = ["session.completed"]
executable = "noko-fixture-handler"

[[startup]]
name = "serve"
executable = "bin/fixture"
"#;

fn time() -> DateTime<Utc> {
    "2025-01-02T03:04:05Z".parse().unwrap()
}

fn id() -> PluginId {
    PluginId::parse("fixture").unwrap()
}

fn admission(binaries: Option<&Path>) -> PluginAdmission {
    PluginAdmission::new(
        Platform::LinuxX64,
        Version::parse("1.0.0").unwrap(),
        binaries,
    )
    .unwrap()
}

fn write_executable(path: &Path) {
    fs::write(path, b"#!/bin/sh\nexit 99\n").unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

struct Fixture {
    _temp: tempfile::TempDir,
    base: PathBuf,
    source: PathBuf,
    binaries: PathBuf,
    store: PluginStore,
}

impl Fixture {
    fn new() -> Self {
        let temporary = tempfile::tempdir().unwrap();
        let base = temporary.path().canonicalize().unwrap();
        let source = base.join("source");
        fs::create_dir_all(source.join("bin")).unwrap();
        fs::write(source.join(MANIFEST_FILE), FIXTURE).unwrap();
        write_executable(&source.join("bin/fixture"));
        let binaries = base.join("binaries");
        fs::create_dir(&binaries).unwrap();
        write_executable(&binaries.join("noko-fixture-handler"));
        let store = PluginStore::create(&base.join("registry")).unwrap();
        Self {
            _temp: temporary,
            base,
            source,
            binaries,
            store,
        }
    }

    fn index(&self) -> PathBuf {
        self.store.path().join("registry.json")
    }
}

#[test]
fn trust_approval_rejects_changed_executable_contents() {
    use noko_plugin::registry::PluginTrustTier;
    let fixture = Fixture::new();
    let admission = admission(Some(&fixture.binaries));
    let lifecycle = PluginLifecycle::new(&fixture.store, &admission);
    let record = lifecycle.link(&fixture.source, time()).unwrap();
    let admitted = admission.admit(&fixture.source).unwrap();
    let approved = admitted.current_binary_digests().unwrap();
    fs::write(fixture.source.join("bin/fixture"), b"#!/bin/sh\nexit 9\n").unwrap();
    assert!(matches!(
        lifecycle.set_trust_with_approved_digests(
            &id(),
            PluginTrustTier::Write,
            Some(&record),
            Some(&approved)
        ),
        Err(LifecycleError::RegistrationChanged)
    ));
    assert_eq!(fixture.store.read().unwrap().get(&id()), Some(&record));
}

#[test]
fn linked_record_pins_executable_contents_and_conservative_tier() {
    let fixture = Fixture::new();
    let policy = admission(Some(&fixture.binaries));
    let record = PluginLifecycle::new(&fixture.store, &policy)
        .link(&fixture.source, time())
        .unwrap();
    let executable = fixture.source.join("bin/fixture");
    let pinned = record.binary_digest(&executable).unwrap();
    assert_eq!(
        record.trust_tier(),
        Some(noko_plugin::registry::PluginTrustTier::Read)
    );
    assert_eq!(pinned, ManifestDigest::of(&fs::read(&executable).unwrap()));
    fs::write(&executable, b"changed").unwrap();
    assert_ne!(pinned, ManifestDigest::of(&fs::read(&executable).unwrap()));
    assert_eq!(
        fixture
            .store
            .read()
            .unwrap()
            .get(&id())
            .unwrap()
            .binary_digest(&executable),
        Some(pinned)
    );
}

#[test]
fn legacy_resolution_pins_read_tier_and_current_executable() {
    use noko_plugin::{registry::PluginTrustTier, resolution::PluginResolver};
    let fixture = Fixture::new();
    let policy = admission(Some(&fixture.binaries));
    let admitted = policy.admit(&fixture.source).unwrap();
    let legacy = PluginRecord::linked(
        id(),
        fixture.source.clone(),
        time(),
        admitted.manifest_digest(),
    )
    .unwrap();
    fixture
        .store
        .update(|snapshot| snapshot.insert(legacy))
        .unwrap();
    PluginResolver::new(&[&fixture.store], &policy)
        .resolve_manifest_action("noko/fixture-read")
        .unwrap();
    let snapshot = fixture.store.read().unwrap();
    let record = snapshot.get(&id()).unwrap();
    assert_eq!(record.trust_tier(), Some(PluginTrustTier::Read));
    let binary = fixture.source.join("bin/fixture");
    assert_eq!(
        record.binary_digest(&binary),
        Some(ManifestDigest::of(&fs::read(&binary).unwrap()))
    );
}

#[test]
fn owner_trust_repins_binary_and_manifest_approval_is_bound() {
    use noko_plugin::registry::PluginTrustTier;
    let fixture = Fixture::new();
    let policy = admission(Some(&fixture.binaries));
    let lifecycle = PluginLifecycle::new(&fixture.store, &policy);
    let admitted = policy.admit(&fixture.source).unwrap();
    assert!(
        lifecycle
            .link_with_approved_manifest(
                &fixture.source,
                time(),
                PluginTrustTier::Write,
                Some(ManifestDigest::of(b"wrong"))
            )
            .is_err()
    );
    let record = lifecycle
        .link_with_approved_manifest(
            &fixture.source,
            time(),
            PluginTrustTier::Write,
            Some(admitted.manifest_digest()),
        )
        .unwrap();
    assert_eq!(record.trust_tier(), Some(PluginTrustTier::Write));
    let binary = fixture.source.join("bin/fixture");
    write_executable(&binary);
    fs::write(&binary, b"#!/bin/sh\nexit 0\n").unwrap();
    let updated = lifecycle.set_trust(&id(), PluginTrustTier::Read).unwrap();
    assert_eq!(updated.trust_tier(), Some(PluginTrustTier::Read));
    assert!(matches!(
        lifecycle.set_trust_if_unchanged(&id(), PluginTrustTier::Write, Some(&record)),
        Err(LifecycleError::RegistrationChanged)
    ));
    assert_eq!(fixture.store.read().unwrap().get(&id()), Some(&updated));
    assert_eq!(
        updated.binary_digest(&binary),
        Some(ManifestDigest::of(&fs::read(binary).unwrap()))
    );
}

#[test]
fn link_disable_enable_and_unlink_preserve_source_and_retained_data() {
    let fixture = Fixture::new();
    let policy = admission(Some(&fixture.binaries));
    let lifecycle = PluginLifecycle::new(&fixture.store, &policy);
    let record = lifecycle.link(&fixture.source, time()).unwrap();
    assert_eq!(record.id(), &id());
    assert_eq!(record.root_path(), fixture.source);
    assert_eq!(record.source_kind(), PluginSource::Linked);
    assert_eq!(
        record.manifest_digest(),
        ManifestDigest::of(FIXTURE.as_bytes())
    );
    assert!(record.enabled());
    assert!(matches!(
        lifecycle.link(&fixture.source, time()),
        Err(LifecycleError::AlreadyRegistered)
    ));

    let admitted = lifecycle.admit_enabled(&id()).unwrap();
    assert_eq!(
        admitted.action("read").unwrap().path(),
        fixture.source.join("bin/fixture")
    );
    assert_eq!(
        admitted.event("respond").unwrap().path(),
        fixture.binaries.join("noko-fixture-handler")
    );
    assert_eq!(
        admitted.startup("serve").unwrap().path(),
        fixture.source.join("bin/fixture")
    );
    assert_eq!(admitted.manifest().actions()[0].host_scopes, ["kv:read"]);
    assert!(admitted.action("riela/fixture-read").is_none());
    admitted.require_current().unwrap();

    let paths = fixture.store.paths(&id());
    fs::write(paths.config.join("settings"), b"fictional config").unwrap();
    fs::write(paths.state.join("state"), b"fictional state").unwrap();
    assert!(!paths.installed.exists());

    lifecycle.disable(&id(), time()).unwrap();
    assert!(matches!(
        lifecycle.admit_enabled(&id()),
        Err(LifecycleError::Disabled)
    ));
    lifecycle.enable(&id(), time()).unwrap();
    assert!(lifecycle.admit_enabled(&id()).is_ok());

    let removed = lifecycle.unlink(&id()).unwrap();
    assert_eq!(removed.source_kind(), PluginSource::Linked);
    assert_eq!(
        fs::read_to_string(fixture.source.join(MANIFEST_FILE)).unwrap(),
        FIXTURE
    );
    assert!(fixture.source.join("bin/fixture").is_file());
    assert_eq!(
        fs::read(paths.config.join("settings")).unwrap(),
        b"fictional config"
    );
    assert_eq!(
        fs::read(paths.state.join("state")).unwrap(),
        b"fictional state"
    );
    assert!(matches!(
        lifecycle.admit_enabled(&id()),
        Err(LifecycleError::NotRegistered)
    ));

    lifecycle.link(&fixture.source, time()).unwrap();
    assert_eq!(
        fs::read(paths.config.join("settings")).unwrap(),
        b"fictional config"
    );
}

#[test]
fn invalid_admission_does_not_change_registration_or_create_plugin_data() {
    let fixture = Fixture::new();
    let working = admission(Some(&fixture.binaries));
    let wrong_platform = PluginAdmission::new(
        Platform::LinuxArm64,
        Version::parse("1.0.0").unwrap(),
        Some(&fixture.binaries),
    )
    .unwrap();
    assert!(matches!(
        PluginLifecycle::new(&fixture.store, &wrong_platform).link(&fixture.source, time()),
        Err(LifecycleError::Manifest(ManifestError::UnsupportedPlatform))
    ));
    let no_bins = admission(None);
    assert!(matches!(
        PluginLifecycle::new(&fixture.store, &no_bins).link(&fixture.source, time()),
        Err(LifecycleError::MissingBinaryDirectory)
    ));
    write_executable(&fixture.source.join("noko-fixture-handler"));
    fs::remove_file(fixture.binaries.join("noko-fixture-handler")).unwrap();
    let lifecycle = PluginLifecycle::new(&fixture.store, &working);
    assert!(lifecycle.link(&fixture.source, time()).is_err());
    assert!(!fixture.index().exists());
    assert!(!fixture.store.paths(&id()).config.exists());
    assert_eq!(fixture.store.read().unwrap().records().len(), 0);
}

#[test]
fn no_follow_admission_refuses_symlink_escapes_writable_and_nonexecutable_entries() {
    let fixture = Fixture::new();
    let policy = admission(Some(&fixture.binaries));
    let lifecycle = PluginLifecycle::new(&fixture.store, &policy);
    let external = fixture.base.join("external");
    write_executable(&external);
    let local = fixture.source.join("bin/fixture");
    fs::remove_file(&local).unwrap();
    symlink(&external, &local).unwrap();
    assert!(lifecycle.link(&fixture.source, time()).is_err());
    fs::remove_file(&local).unwrap();
    fs::hard_link(&external, &local).unwrap();
    assert!(lifecycle.link(&fixture.source, time()).is_err());
    fs::remove_file(&local).unwrap();
    fs::create_dir(&local).unwrap();
    assert!(lifecycle.link(&fixture.source, time()).is_err());
    fs::remove_dir(&local).unwrap();

    for mode in [0o600, 0o777, 0o4700] {
        write_executable(&local);
        fs::set_permissions(&local, fs::Permissions::from_mode(mode)).unwrap();
        assert!(
            matches!(
                lifecycle.link(&fixture.source, time()),
                Err(LifecycleError::InvalidSource)
            ),
            "{mode:o}"
        );
    }
    write_executable(&local);
    let approved = fixture.binaries.join("noko-fixture-handler");
    fs::remove_file(&approved).unwrap();
    symlink(&external, &approved).unwrap();
    assert!(lifecycle.link(&fixture.source, time()).is_err());
    fs::remove_file(approved).unwrap();

    let moved = fixture.base.join("moved-bin");
    fs::rename(fixture.source.join("bin"), &moved).unwrap();
    symlink(&moved, fixture.source.join("bin")).unwrap();
    assert!(lifecycle.link(&fixture.source, time()).is_err());
    assert!(!fixture.index().exists());
}

#[test]
fn pins_reject_replacement_despite_same_contents_and_enable_checks_recorded_manifest() {
    let fixture = Fixture::new();
    let policy = admission(Some(&fixture.binaries));
    let lifecycle = PluginLifecycle::new(&fixture.store, &policy);
    lifecycle.link(&fixture.source, time()).unwrap();
    let admitted = lifecycle.admit_enabled(&id()).unwrap();
    let path = admitted.action("read").unwrap().path();
    fs::rename(path, fixture.source.join("bin/retained")).unwrap();
    write_executable(path);
    assert!(matches!(
        admitted.action("read").unwrap().require_current(),
        Err(LifecycleError::Filesystem(FsafeError::IdentityChanged))
    ));

    lifecycle.disable(&id(), time()).unwrap();
    let original = fs::read(fixture.index()).unwrap();
    fs::write(
        fixture.source.join(MANIFEST_FILE),
        FIXTURE.replace("1.2.3", "1.2.4"),
    )
    .unwrap();
    assert!(matches!(
        lifecycle.enable(&id(), time()),
        Err(LifecycleError::RegistrationChanged)
    ));
    assert_eq!(fs::read(fixture.index()).unwrap(), original);
    assert!(matches!(
        lifecycle.admit_enabled(&id()),
        Err(LifecycleError::Disabled)
    ));

    fs::rename(&fixture.source, fixture.base.join("unavailable-source")).unwrap();
    lifecycle.unlink(&id()).unwrap();
    assert!(
        fixture
            .base
            .join("unavailable-source/bin/retained")
            .is_file()
    );
}

#[test]
fn rejects_overlapping_storage_and_wrong_unlink_source_kind() {
    let fixture = Fixture::new();
    let policy = admission(Some(&fixture.binaries));
    let lifecycle = PluginLifecycle::new(&fixture.store, &policy);
    for path in [
        fixture.base.as_path(),
        fixture.store.path(),
        &fixture.store.path().join("config"),
    ] {
        assert!(matches!(
            lifecycle.link(path, time()),
            Err(LifecycleError::OverlappingStorage)
        ));
    }
    fixture
        .store
        .update(|records| {
            records.insert(PluginRecord::installed(
                id(),
                fixture.store.path(),
                Url::parse("https://example.invalid/imagined").unwrap(),
                time(),
                ManifestDigest::of(FIXTURE.as_bytes()),
            )?)
        })
        .unwrap();
    let original = fs::read(fixture.index()).unwrap();
    assert!(matches!(
        lifecycle.unlink(&id()),
        Err(LifecycleError::WrongSourceKind)
    ));
    assert_eq!(fs::read(fixture.index()).unwrap(), original);
}

#[test]
fn manifest_content_is_bounded_and_symlink_manifest_is_refused() {
    let fixture = Fixture::new();
    let policy = admission(Some(&fixture.binaries));
    let manifest = fixture.source.join(MANIFEST_FILE);
    fs::File::options()
        .write(true)
        .open(&manifest)
        .unwrap()
        .set_len(MAX_PLUGIN_MANIFEST_BYTES + 1)
        .unwrap();
    assert!(matches!(
        policy.admit(&fixture.source),
        Err(LifecycleError::Filesystem(FsafeError::TooLarge))
    ));
    fs::remove_file(&manifest).unwrap();
    let external = fixture.base.join("independent-manifest");
    fs::write(&external, FIXTURE).unwrap();
    symlink(&external, &manifest).unwrap();
    assert!(policy.admit(&fixture.source).is_err());
}

#[test]
fn legacy_write_scope_migrates_to_write_and_marks_notice() {
    use noko_plugin::{registry::PluginTrustTier, resolution::PluginResolver};
    let fixture = Fixture::new();
    fs::write(
        fixture.source.join(MANIFEST_FILE),
        FIXTURE.replace("kv:read", "kv:write"),
    )
    .unwrap();
    let policy = admission(Some(&fixture.binaries));
    let admitted = policy.admit(&fixture.source).unwrap();
    let legacy = PluginRecord::linked(
        id(),
        fixture.source.clone(),
        time(),
        admitted.manifest_digest(),
    )
    .unwrap();
    fixture
        .store
        .update(|snapshot| snapshot.insert(legacy))
        .unwrap();
    PluginResolver::new(&[&fixture.store], &policy)
        .resolve_manifest_action("noko/fixture-read")
        .unwrap();
    let snapshot = fixture.store.read().unwrap();
    let record = snapshot.get(&id()).unwrap();
    assert_eq!(record.trust_tier(), Some(PluginTrustTier::Write));
    assert!(record.trust_tier_migrated());
}
