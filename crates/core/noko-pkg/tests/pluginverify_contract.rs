#![cfg(unix)]

use noko_fsafe::Root;
use noko_pkg::{
    installed::{InstalledError, InstalledReader},
    integrity::{IntegrityError, inspect_package},
    manifest::{INTEGRITY_FORMAT, ManifestError},
    pluginverify::{
        ExpectedPluginDependency, PluginExecutable, PluginStore, PluginVerifyError,
        with_verified_plugin_dependency,
    },
    store_lock::StoreGuard,
};
use noko_registry::catalog::PluginScope;
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::mpsc,
    time::Duration,
};

const ACTION: &[u8] = b"#!/bin/sh\nexit 0\n";
const PLUGIN: &str = r#"
id = "fixture"
name = "Fixture plugin"
version = "1.0.0"
[[actions]]
name = "run"
executable = "bin/run"
workflow_ids = ["noko/sample", "riela/legacy-sample"]
host_scopes = ["read"]
"#;

struct Store {
    root: PathBuf,
    tree: PathBuf,
    lockfile: PathBuf,
    reader: InstalledReader,
}

impl Store {
    fn new(base: &Path, name: &str) -> Self {
        let scope = base.join(name);
        let root = scope.join("packages");
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join(".packages.lock"), []).unwrap();
        let reader = InstalledReader::new(root.clone(), scope.clone());
        let store = Self {
            tree: root.join("fixture"),
            lockfile: scope.join("noko-lock.json"),
            root,
            reader,
        };
        store.set_entry(None);
        store
    }

    fn plant_plugin(&self, executable: &str) -> String {
        fs::create_dir_all(&self.tree).unwrap();
        fs::write(
            self.tree.join("noko-plugin.toml"),
            PLUGIN.replace("bin/run", executable),
        )
        .unwrap();
        if executable == "bin/run" {
            fs::create_dir(self.tree.join("bin")).unwrap();
            let file = self.tree.join(executable);
            fs::write(&file, ACTION).unwrap();
            fs::set_permissions(file, fs::Permissions::from_mode(0o755)).unwrap();
        }
        let digest = inspect_package(&self.tree).unwrap().digest().to_owned();
        self.pin(&digest);
        digest
    }

    fn pin(&self, digest: &str) {
        self.set_entry(Some(json!({
            "name":"fixture", "version":"1.0.0", "kind":"plugin", "registry":"checked-registry",
            "source":{"kind":"installed"},
            "integrity":{"algorithm":"sha256","format":INTEGRITY_FORMAT,"digest":digest}
        })));
    }

    fn set_entry(&self, entry: Option<Value>) {
        let packages = entry.map_or_else(|| json!({}), |entry| json!({"fixture":entry}));
        fs::write(
            &self.lockfile,
            serde_json::to_vec(&json!({
                "lockfileVersion":1, "generatedBy":"noko", "packages":packages
            }))
            .unwrap(),
        )
        .unwrap();
    }

    fn candidate(&self, scope: PluginScope) -> PluginStore<'_> {
        PluginStore {
            scope,
            reader: &self.reader,
        }
    }
}

fn expected() -> ExpectedPluginDependency<'static> {
    ExpectedPluginDependency {
        package_name: "fixture",
        package_version: "1.0.0",
        registry_id: Some("checked-registry"),
        plugin_id: "fixture",
        plugin_version: "1.0.0",
        workflow_id: "noko/sample",
        action_name: "run",
        pinned_executable: Path::new("bin/run"),
        manifest_digest: None,
    }
}

fn raw_hash(bytes: &[u8]) -> [u8; 32] {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .try_into()
        .unwrap()
}

#[test]
fn pluginverify_checks_exact_action_manifest_and_keeps_shared_through_access() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let store = Store::new(&base, "project");
    let digest = store.plant_plugin("bin/run");
    let wanted = ExpectedPluginDependency {
        workflow_id: "riela/legacy-sample",
        manifest_digest: Some(raw_hash(PLUGIN.as_bytes())),
        ..expected()
    };
    let (started_send, started) = mpsc::channel();
    let (acquired_send, acquired) = mpsc::channel();
    let mut writer = None;
    let outcome = with_verified_plugin_dependency(
        &[store.candidate(PluginScope::Project)],
        &wanted,
        |root, verified| {
            assert_eq!(
                root.identity(),
                Root::open(&store.tree, true, None).unwrap().identity()
            );
            assert_eq!(verified.package_digest, digest);
            assert_eq!(verified.manifest_digest, wanted.manifest_digest.unwrap());
            assert_eq!(verified.scope, PluginScope::Project);
            assert_eq!(verified.binding.host_scopes, ["read"]);
            assert_eq!(
                verified.executable,
                PluginExecutable::PackageRelative("bin/run".into())
            );
            let packages = store.root.clone();
            writer = Some(std::thread::spawn(move || {
                started_send.send(()).unwrap();
                let _exclusive =
                    StoreGuard::exclusive(Root::open(&packages, true, None).unwrap()).unwrap();
                acquired_send.send(()).unwrap();
            }));
            started.recv_timeout(Duration::from_secs(2)).unwrap();
            assert!(matches!(
                acquired.recv_timeout(Duration::from_millis(40)),
                Err(mpsc::RecvTimeoutError::Timeout)
            ));
            Ok(root.read_file("bin/run", 1024)?)
        },
    )
    .unwrap();
    assert_eq!(outcome, ACTION);
    acquired.recv_timeout(Duration::from_secs(2)).unwrap();
    writer.unwrap().join().unwrap();

    let file = store.tree.join("noko-plugin.toml");
    fs::write(
        &file,
        format!("# Changed raw spelling, same typed metadata\n{PLUGIN}"),
    )
    .unwrap();
    assert_eq!(inspect_package(&store.tree).unwrap().digest(), digest);
    assert!(matches!(
        with_verified_plugin_dependency(
            &[store.candidate(PluginScope::Project)],
            &wanted,
            |_, _| -> Result<(), PluginVerifyError> { panic!("raw manifest drift cannot be used") }
        ),
        Err(PluginVerifyError::ManifestMismatch)
    ));
}

#[test]
fn pluginverify_rejects_stale_winner_and_incomplete_install_without_falling_through() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let higher = Store::new(&base, "project");
    let lower = Store::new(&base, "user");
    higher.plant_plugin("bin/run");
    let low_digest = lower.plant_plugin("bin/run");
    let candidates = [
        lower.candidate(PluginScope::User),
        higher.candidate(PluginScope::Project),
    ];
    let high_lock = fs::read(&higher.lockfile).unwrap();
    let high_payload = higher.tree.join("bin/run");
    fs::write(&high_payload, b"#!/bin/sh\nexit 1\n").unwrap();
    assert_ne!(inspect_package(&higher.tree).unwrap().digest(), low_digest);
    assert!(matches!(
        with_verified_plugin_dependency(&candidates, &expected(), |_, _| -> Result<(), PluginVerifyError> { panic!("stale winner") }),
        Err(PluginVerifyError::DigestMismatch(name)) if name == "fixture"
    ));
    assert_eq!(fs::read(&higher.lockfile).unwrap(), high_lock);
    assert_eq!(fs::read(&high_payload).unwrap(), b"#!/bin/sh\nexit 1\n");
    assert_eq!(fs::read(lower.tree.join("bin/run")).unwrap(), ACTION);

    higher.set_entry(None);
    assert!(matches!(
        with_verified_plugin_dependency::<()>(&candidates, &expected(), |_, _| panic!(
            "untrusted present tree"
        )),
        Err(PluginVerifyError::Installed(InstalledError::InvalidTrust))
    ));
    fs::remove_dir_all(&higher.tree).unwrap();
    let verified = with_verified_plugin_dependency(&candidates, &expected(), |_, verified| {
        Ok(verified.clone())
    })
    .unwrap();
    assert_eq!(verified.scope, PluginScope::User);
    assert_eq!(verified.package_digest, low_digest);
}

#[test]
fn pluginverify_refuses_wrong_pins_ambiguous_stores_and_pending_journals() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let higher = Store::new(&base, "project");
    let lower = Store::new(&base, "user");
    higher.plant_plugin("bin/run");
    lower.plant_plugin("bin/run");
    let candidates = [
        higher.candidate(PluginScope::Project),
        lower.candidate(PluginScope::User),
    ];
    for wrong in [
        ExpectedPluginDependency {
            package_version: "2.0.0",
            ..expected()
        },
        ExpectedPluginDependency {
            plugin_version: "2.0.0",
            ..expected()
        },
        ExpectedPluginDependency {
            plugin_id: "different",
            ..expected()
        },
        ExpectedPluginDependency {
            registry_id: Some("wrong-registry"),
            ..expected()
        },
    ] {
        assert!(matches!(
            with_verified_plugin_dependency(
                &candidates,
                &wrong,
                |_, _| -> Result<(), PluginVerifyError> { panic!("wrong identity") }
            ),
            Err(PluginVerifyError::IdentityMismatch(_))
        ));
    }
    for wrong in [
        ExpectedPluginDependency {
            workflow_id: "riela/sample",
            ..expected()
        },
        ExpectedPluginDependency {
            action_name: "other",
            ..expected()
        },
        ExpectedPluginDependency {
            pinned_executable: Path::new("bin//run"),
            ..expected()
        },
    ] {
        assert!(matches!(
            with_verified_plugin_dependency(
                &candidates,
                &wrong,
                |_, _| -> Result<(), PluginVerifyError> { panic!("wrong action") }
            ),
            Err(PluginVerifyError::BindingMismatch(_))
        ));
    }
    let ambiguous = [
        higher.candidate(PluginScope::Project),
        lower.candidate(PluginScope::Project),
    ];
    assert!(matches!(
        with_verified_plugin_dependency(
            &ambiguous,
            &expected(),
            |_, _| -> Result<(), PluginVerifyError> { panic!("ambiguous rank") }
        ),
        Err(PluginVerifyError::AmbiguousStore(PluginScope::Project))
    ));

    let original_lock = fs::read(&higher.lockfile).unwrap();
    let parsed: Value = serde_json::from_slice(&original_lock).unwrap();
    let duplicate = &parsed["packages"]["fixture"];
    fs::write(
        &higher.lockfile,
        format!(
            "{{\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{{\"fixture\":{duplicate},\"fixture\":{duplicate}}}}}"
        ),
    )
    .unwrap();
    assert!(matches!(
        with_verified_plugin_dependency::<()>(&candidates, &expected(), |_, _| panic!(
            "duplicate lock entry"
        )),
        Err(PluginVerifyError::Installed(InstalledError::Lockfile(_)))
    ));
    fs::write(&higher.lockfile, original_lock).unwrap();

    fs::write(higher.root.join(".pkg-txn.json"), b"pending fixture").unwrap();
    assert!(matches!(
        with_verified_plugin_dependency(
            &candidates,
            &expected(),
            |_, _| -> Result<(), PluginVerifyError> { panic!("pending winner") }
        ),
        Err(PluginVerifyError::Installed(
            InstalledError::PendingPackageTransaction
        ))
    ));
}

#[test]
fn pluginverify_distinguishes_shipped_names_and_native_bundle_declarations() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let shipped = Store::new(&base, "shipped");
    shipped.plant_plugin("noko-host-action");
    let wanted = ExpectedPluginDependency {
        pinned_executable: Path::new("noko-host-action"),
        ..expected()
    };
    let selected = with_verified_plugin_dependency(
        &[shipped.candidate(PluginScope::User)],
        &wanted,
        |_, verified| Ok(verified.executable.clone()),
    )
    .unwrap();
    assert_eq!(
        selected,
        PluginExecutable::Shipped("noko-host-action".into())
    );
    assert!(!shipped.tree.join("noko-host-action").exists());

    let native = Store::new(&base, "native");
    fs::create_dir(&native.tree).unwrap();
    let digest = format!("sha256:{}", "0".repeat(64));
    let manifest = serde_json::to_vec(&json!({
        "name":"fixture","version":"1.0.0","kind":"plugin",
        "plugins":[{"name":"fixture","version":"1.0.0","sourcePath":"native.bundle",
            "execution":{"kind":"native-bundle","abiVersion":1}}],
        "integrity":{"algorithm":"sha256","format":INTEGRITY_FORMAT,"digest":digest}
    }))
    .unwrap();
    fs::write(native.tree.join("riela-package.json"), &manifest).unwrap();
    assert!(inspect_package(&native.tree).is_err());
    fs::write(native.tree.join("noko-package.json"), &manifest).unwrap();
    assert!(matches!(
        inspect_package(&native.tree),
        Err(IntegrityError::Manifest(
            ManifestError::UnsupportedNativeBundle
        ))
    ));
    native.pin(&digest);
    let candidates = [
        native.candidate(PluginScope::Project),
        shipped.candidate(PluginScope::User),
    ];
    assert!(matches!(
        with_verified_plugin_dependency(
            &candidates,
            &wanted,
            |_, _| -> Result<(), PluginVerifyError> { panic!("native bundle selected") }
        ),
        Err(PluginVerifyError::Installed(InstalledError::Inspection(
            IntegrityError::Manifest(ManifestError::UnsupportedNativeBundle)
        )))
    ));
}
