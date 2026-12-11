#![cfg(unix)]

use std::{fs, os::unix::fs::PermissionsExt};

use chrono::Utc;
use noko_plugin::{
    lifecycle::{InstallOptions, LifecycleError, PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, Platform, PluginId},
    registry::{PluginStore, PluginTrustTier},
};
use semver::Version;

#[test]
fn write_trusted_update_requires_approved_executable_digest() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let store = PluginStore::create(&base.join("registry")).unwrap();
    let admission =
        PluginAdmission::new(Platform::LinuxX64, Version::parse("1.0.0").unwrap(), None).unwrap();
    let lifecycle = PluginLifecycle::new(&store, &admission);
    let id = PluginId::parse("fixture").unwrap();
    let manifest = r#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[actions]]
name = "write"
executable = "bin/action"
workflow_ids = ["noko/fixture-write"]
host_scopes = ["kv:write"]
"#;
    let source = |name: &str, bytes: &[u8]| {
        let path = base.join(name);
        fs::create_dir_all(path.join("bin")).unwrap();
        fs::write(path.join(MANIFEST_FILE), manifest).unwrap();
        let executable = path.join("bin/action");
        fs::write(&executable, bytes).unwrap();
        fs::set_permissions(executable, fs::Permissions::from_mode(0o700)).unwrap();
        path
    };
    let original = source("original", b"original executable");
    let matching = source("matching", b"original executable");
    let changed = source("changed", b"changed executable");
    lifecycle
        .install_local(&original, Utc::now(), InstallOptions::default())
        .unwrap();
    let admitted = lifecycle.admit_enabled(&id).unwrap();
    let approved = admitted.current_binary_digests().unwrap();
    let record = store.read().unwrap().get(&id).unwrap().clone();
    lifecycle
        .set_trust_with_approved_digests(
            &id,
            PluginTrustTier::Write,
            Some(&record),
            Some(&approved),
        )
        .unwrap();
    let matching_record = lifecycle
        .update_local(&id, &matching, Utc::now(), InstallOptions::default())
        .unwrap();
    assert_eq!(matching_record.trust_tier(), Some(PluginTrustTier::Write));
    assert!(matches!(
        lifecycle.update_local(&id, &changed, Utc::now(), InstallOptions::default()),
        Err(LifecycleError::ApprovedExecutableChanged)
    ));
    assert_eq!(store.read().unwrap().get(&id), Some(&matching_record));
    assert_eq!(
        fs::read(matching_record.root_path().join("bin/action")).unwrap(),
        b"original executable"
    );
    assert_eq!(
        lifecycle
            .admit_enabled(&id)
            .unwrap()
            .current_binary_digests()
            .unwrap(),
        approved
    );
    assert!(!store.path().join(".installed-transaction.json").exists());
    lifecycle
        .set_trust_with_approved_digests(
            &id,
            PluginTrustTier::Emit,
            Some(&matching_record),
            Some(&approved),
        )
        .unwrap();
    let emit_record = store.read().unwrap().get(&id).unwrap().clone();
    assert!(matches!(
        lifecycle.update_local(&id, &changed, Utc::now(), InstallOptions::default()),
        Err(LifecycleError::ApprovedExecutableChanged)
    ));
    assert_eq!(store.read().unwrap().get(&id), Some(&emit_record));

    lifecycle
        .set_trust_with_approved_digests(&id, PluginTrustTier::Read, Some(&emit_record), None)
        .unwrap();
    let read_record = lifecycle
        .update_local(&id, &changed, Utc::now(), InstallOptions::default())
        .unwrap();
    assert_eq!(read_record.trust_tier(), Some(PluginTrustTier::Read));
    let new_digests = lifecycle
        .admit_enabled(&id)
        .unwrap()
        .current_binary_digests()
        .unwrap();
    assert_ne!(new_digests, approved);
    for (path, digest) in &new_digests {
        assert_eq!(read_record.binary_digest(path), Some(*digest));
    }
    assert_eq!(
        fs::read(read_record.root_path().join("bin/action")).unwrap(),
        b"changed executable"
    );
    assert!(!store.path().join(".installed-transaction.json").exists());
}
