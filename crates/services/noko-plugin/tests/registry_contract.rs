#![cfg(unix)]

use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
    process::Command,
    thread,
    time::Duration,
};

use chrono::{DateTime, Utc};
use noko_fsafe::FsafeError;
use noko_plugin::{
    manifest::PluginId,
    registry::{
        MAX_REGISTRY_BYTES, ManifestDigest, PluginRecord, PluginSource, PluginStore, RegistryError,
    },
};
use url::Url;

const MARKER: &str = "registry-worker-id";

fn date() -> DateTime<Utc> {
    "2025-01-02T03:04:05Z".parse().unwrap()
}

fn fixture() -> (tempfile::TempDir, PathBuf) {
    let temporary = tempfile::tempdir().unwrap();
    let scope = temporary
        .path()
        .canonicalize()
        .unwrap()
        .join(".noko/plugins");
    (temporary, scope)
}

fn id(value: &str) -> PluginId {
    PluginId::parse(value).unwrap()
}

fn installed(scope: &Path, name: &str) -> PluginRecord {
    PluginRecord::installed(
        id(name),
        scope,
        Url::parse("https://example.invalid/fixture").unwrap(),
        date(),
        ManifestDigest::of(b"invented manifest bytes"),
    )
    .unwrap()
}

fn mode(path: &Path) -> u32 {
    path.metadata().unwrap().permissions().mode() & 0o7777
}

#[test]
fn owner_storage_and_sorted_records_keep_installed_and_linked_roots_distinct() {
    let (temp, scope) = fixture();
    let source = temp.path().canonicalize().unwrap().join("linked source");
    fs::create_dir(&source).unwrap();
    let store = PluginStore::create(&scope).unwrap();
    assert_eq!(mode(&scope), 0o700);
    assert_eq!(mode(&scope.join(".registry.lock")), 0o600);
    assert_eq!(store.read().unwrap().records().len(), 0);

    let linked = PluginRecord::linked(
        id("alpha"),
        source.clone(),
        date(),
        ManifestDigest::of(b"linked bytes"),
    )
    .unwrap();
    store
        .update(|snapshot| {
            snapshot.insert(installed(&scope, "zeta"))?;
            snapshot.insert(linked)?;
            Ok(())
        })
        .unwrap();
    let data = store.prepare_data_dirs(&id("zeta")).unwrap();
    for directory in [
        data.config.as_path(),
        data.state.as_path(),
        data.logs.as_path(),
    ] {
        assert_eq!(mode(directory), 0o700);
    }
    assert_eq!(data.log_file(), scope.join("logs/zeta/plugin.jsonl"));
    assert!(!data.installed.exists());
    assert_eq!(mode(&scope.join("registry.json")), 0o600);

    let reopened = PluginStore::open(&scope).unwrap();
    let records = reopened.read().unwrap();
    assert_eq!(
        records
            .records()
            .map(|record| record.id().as_str())
            .collect::<Vec<_>>(),
        ["alpha", "zeta"]
    );
    let alpha = records.get(&id("alpha")).unwrap();
    assert_eq!(alpha.source_kind(), PluginSource::Linked);
    assert_eq!(alpha.root_path(), source);
    assert_eq!(alpha.source_uri().to_file_path().unwrap(), source);
    let zeta = records.get(&id("zeta")).unwrap();
    assert_eq!(zeta.source_kind(), PluginSource::Installed);
    assert_eq!(zeta.root_path(), data.installed);
    assert_eq!(zeta.installed_at(), date());
    assert_eq!(
        zeta.manifest_digest(),
        ManifestDigest::of(b"invented manifest bytes")
    );

    let bytes = fs::read_to_string(scope.join("registry.json")).unwrap();
    assert!(bytes.starts_with("{\"records\":[{\"enabled\":true,\"binary_digests\":{},\"trust_tier\":null,\"id\":\"alpha\","));
    assert!(bytes.ends_with("],\"version\":1}\n"));
    fs::write(data.config.join("fixture-settings"), b"fixture settings").unwrap();
    reopened
        .update(|records| {
            records.remove(&id("alpha"));
            records
                .get_mut(&id("zeta"))
                .unwrap()
                .set_enabled(false, date())?;
            Ok(())
        })
        .unwrap();
    assert!(source.is_dir());
    assert_eq!(
        fs::read(data.config.join("fixture-settings")).unwrap(),
        b"fixture settings"
    );
    assert!(!reopened.read().unwrap().get(&id("zeta")).unwrap().enabled());
}

#[test]
fn updating_rejects_invalid_records_and_failed_callbacks_leave_exact_bytes() {
    let (temp, scope) = fixture();
    let store = PluginStore::create(&scope).unwrap();
    store
        .update(|records| records.insert(installed(&scope, "existing")))
        .unwrap();
    let index = scope.join("registry.json");
    let original = fs::read(&index).unwrap();
    assert!(matches!(
        store.update(|records| {
            records.insert(installed(&scope, "new"))?;
            Err::<(), _>(RegistryError::InvalidRecord)
        }),
        Err(RegistryError::InvalidRecord)
    ));
    let wrong_scope = temp.path().canonicalize().unwrap().join("other");
    assert!(matches!(
        store.update(|records| records.insert(installed(&wrong_scope, "wrong"))),
        Err(RegistryError::InvalidRecord)
    ));
    assert!(matches!(
        store.update(|records| records.insert(installed(&scope, "existing"))),
        Err(RegistryError::DuplicateRecord)
    ));
    assert!(matches!(
        store.update(|records| {
            *records.get_mut(&id("existing")).unwrap() = installed(&scope, "different");
            Ok(())
        }),
        Err(RegistryError::InvalidRecord)
    ));
    let bad_link = PluginRecord::linked(
        id("inside"),
        scope.join("installed/inside"),
        date(),
        ManifestDigest::of(b"fixture"),
    )
    .unwrap();
    assert!(matches!(
        store.update(|records| records.insert(bad_link)),
        Err(RegistryError::InvalidRecord)
    ));
    assert_eq!(fs::read(index).unwrap(), original);
}

#[test]
fn strict_bounded_index_rejects_unknown_duplicate_and_mismatched_records() {
    let (_temp, scope) = fixture();
    let store = PluginStore::create(&scope).unwrap();
    store
        .update(|records| records.insert(installed(&scope, "existing")))
        .unwrap();
    let index = scope.join("registry.json");
    let original = fs::read_to_string(&index).unwrap();
    let row = &original["{\"records\":[".len()..original.find("],\"version\":").unwrap()];
    let examples = [
        original.replacen("\"version\":1", "\"version\":1,\"version\":1", 1),
        original.replacen("\"version\":1", "\"version\":2", 1),
        original.replacen("\"version\":1", "\"unknown\":1,\"version\":1", 1),
        original.replacen("\"enabled\":true", "\"enabled\":true,\"enabled\":false", 1),
        original.replacen(
            "\"enabled\":true",
            "\"unexpected\":true,\"enabled\":false",
            1,
        ),
        format!("{{\"records\":[{row},{row}],\"version\":1}}"),
        original.replacen("/installed/existing", "/installed/other", 1),
        original.replacen(
            "\"source_kind\":\"Installed\"",
            "\"source_kind\":\"Linked\"",
            1,
        ),
        original.replacen("\"updated_at\":\"2025", "\"updated_at\":\"2024", 1),
        original.replacen(
            &ManifestDigest::of(b"invented manifest bytes").to_string(),
            "invalid",
            1,
        ),
    ];
    for example in examples {
        assert_ne!(example, original);
        fs::write(&index, example).unwrap();
        assert!(store.read().is_err());
    }
    fs::File::options()
        .write(true)
        .open(index)
        .unwrap()
        .set_len(MAX_REGISTRY_BYTES + 1)
        .unwrap();
    assert!(matches!(store.read(), Err(RegistryError::Limit)));
}

#[test]
fn reads_refuse_unsafe_scope_metadata_and_replaced_lock() {
    let (temp, scope) = fixture();
    assert!(PluginStore::open(&scope).is_err());
    assert!(!scope.exists());
    let store = PluginStore::create(&scope).unwrap();
    store
        .update(|records| records.insert(installed(&scope, "existing")))
        .unwrap();

    let index = scope.join("registry.json");
    fs::set_permissions(&index, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(matches!(
        store.read(),
        Err(RegistryError::Filesystem(FsafeError::PermissiveMode))
    ));
    fs::set_permissions(&index, fs::Permissions::from_mode(0o600)).unwrap();
    let other = temp.path().join("metadata-hardlink");
    fs::hard_link(&index, &other).unwrap();
    assert!(matches!(
        store.read(),
        Err(RegistryError::Filesystem(FsafeError::HardLinked))
    ));
    fs::remove_file(&other).unwrap();
    fs::rename(&index, &other).unwrap();
    symlink(&other, &index).unwrap();
    assert!(store.read().is_err());
    fs::remove_file(&index).unwrap();

    let lock = scope.join(".registry.lock");
    let moved = scope.join("original-lock");
    fs::rename(&lock, &moved).unwrap();
    assert!(store.read().is_err());
    assert!(!lock.exists(), "a read must never create a lock generation");
    fs::hard_link(&moved, &lock).unwrap();
    assert!(PluginStore::open(&scope).is_err());
    fs::remove_file(&lock).unwrap();
    fs::File::options()
        .write(true)
        .create_new(true)
        .open(&lock)
        .unwrap();
    fs::set_permissions(&lock, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(matches!(store.read(), Err(RegistryError::InvalidStorage)));
    fs::set_permissions(&scope, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(PluginStore::open(&scope).is_err());
}

#[test]
fn process_writers_merge_without_lost_updates() {
    let (temp, scope) = fixture();
    let store = PluginStore::create(&scope).unwrap();
    let test_exe = std::env::current_exe().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let mut workers = Vec::new();
    for index in 0..8 {
        let to_run = format!("worker-{index}");
        let launcher = base.join(&to_run);
        fs::create_dir(&launcher).unwrap();
        fs::write(launcher.join(MARKER), to_run).unwrap();
        workers.push(
            Command::new(&test_exe)
                .args(["--exact", "registry_update_worker"])
                .current_dir(launcher)
                .spawn()
                .unwrap(),
        );
    }
    for mut worker in workers {
        assert!(worker.wait().unwrap().success());
    }
    assert_eq!(store.read().unwrap().records().count(), 8);
}

#[test]
fn registry_update_worker() {
    let working = std::env::current_dir().unwrap();
    let marker = working.join(MARKER);
    if !marker.is_file() {
        return;
    }
    let worker = fs::read_to_string(marker).unwrap();
    let scope = working.parent().unwrap().join(".noko/plugins");
    PluginStore::open(&scope)
        .unwrap()
        .update(|records| {
            thread::sleep(Duration::from_millis(7));
            records.insert(installed(&scope, &worker))
        })
        .unwrap();
}
