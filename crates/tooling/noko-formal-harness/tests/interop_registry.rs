#[cfg(unix)]
#[test]
fn registry_tree_digest_observes_paths_modes_and_content() {
    use noko_formal_harness::interop::registry::tree_digest;
    use std::{fs, os::unix::fs::PermissionsExt};
    let root = tempfile::tempdir().unwrap();
    let file = root.path().join("entry");
    fs::write(&file, b"before").unwrap();
    let original = tree_digest(root.path()).unwrap();
    fs::write(&file, b"after").unwrap();
    assert_ne!(original, tree_digest(root.path()).unwrap());
    fs::write(&file, b"before").unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    let changed_mode = tree_digest(root.path()).unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o700)).unwrap();
    assert_ne!(changed_mode, tree_digest(root.path()).unwrap());
    fs::rename(&file, root.path().join("renamed")).unwrap();
    assert_ne!(changed_mode, tree_digest(root.path()).unwrap());
}

#[cfg(unix)]
#[test]
fn clean_registry_recovers_to_riela_tree() {
    use noko_formal_harness::interop::registry::tree_digest;
    use noko_registry::mutable::MutableRegistry;
    use std::{collections::BTreeMap, fs, os::unix::fs::PermissionsExt, path::Path};
    let fixture =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/golden/interop/c-registry");
    let cases: serde_json::Value =
        serde_json::from_slice(&fs::read(fixture.join("cases.json")).unwrap()).unwrap();
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("registry");
    fs::create_dir(&registry).unwrap();
    for entry in cases["clean"].as_array().unwrap() {
        let name = entry["path"].as_str().unwrap();
        let dest = registry.join(name);
        if entry["kind"] == "directory" {
            fs::create_dir_all(&dest).unwrap();
        } else {
            fs::copy(fixture.join("clean").join(name), &dest).unwrap();
        }
        fs::set_permissions(
            &dest,
            fs::Permissions::from_mode(entry["mode"].as_u64().unwrap() as u32),
        )
        .unwrap();
    }
    let temp_snapshots = base.join("snapshots");
    fs::create_dir(&temp_snapshots).unwrap();
    let store = MutableRegistry::new(registry.clone(), temp_snapshots);
    // Recovery runs before origin lookup. An absent pinned origin avoids creating
    // an unrelated, path-derived lock in the copied tree during lookup.
    assert!(matches!(
        store.open_pinned_for_execution("absent", "", "", &|_| false),
        Err(noko_registry::mutable::MutableError::RevisionChangedBeforeLaunch)
    ));
    let expected: BTreeMap<_, _> = cases["recovered"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| {
            (
                entry["path"].as_str().unwrap().to_owned(),
                noko_formal_harness::interop::registry::TreeEntry {
                    mode: entry["mode"].as_u64().unwrap() as u32,
                    sha256: entry["sha256"].as_str().map(str::to_owned),
                },
            )
        })
        .collect();
    assert_eq!(tree_digest(&registry).unwrap(), expected);
}

#[cfg(unix)]
const PHASES: [&str; 5] = [
    "prepared",
    "movingOriginal",
    "originalBackedUp",
    "publishingReplacement",
    "replacementPublished",
];

#[cfg(unix)]
fn fixture_root() -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/golden/interop/c-registry")
}

#[cfg(unix)]
fn manifest_digest(
    entries: &serde_json::Value,
) -> std::collections::BTreeMap<String, noko_formal_harness::interop::registry::TreeEntry> {
    entries
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| {
            (
                entry["path"].as_str().unwrap().to_owned(),
                noko_formal_harness::interop::registry::TreeEntry {
                    mode: entry["mode"].as_u64().unwrap() as u32,
                    sha256: entry["sha256"].as_str().map(str::to_owned),
                },
            )
        })
        .collect()
}

#[cfg(unix)]
fn restore_interrupted(phase: &str, registry: &std::path::Path, cases: &serde_json::Value) {
    use std::{fs, os::unix::fs::PermissionsExt};
    let source = fixture_root().join(phase).join("interrupted");
    fs::create_dir_all(registry).unwrap();
    let entries = cases["phase_manifests"][phase]["interrupted"]
        .as_array()
        .unwrap();
    for entry in entries {
        let name = entry["path"].as_str().unwrap();
        let dest = registry.join(name);
        match entry["kind"].as_str().unwrap() {
            "directory" => fs::create_dir_all(&dest).unwrap(),
            "file" => {
                fs::copy(source.join(name), &dest).unwrap();
            }
            kind => panic!("unexpected captured entry kind: {kind}"),
        }
        fs::set_permissions(
            &dest,
            fs::Permissions::from_mode(entry["mode"].as_u64().unwrap() as u32),
        )
        .unwrap();
    }
    assert_eq!(
        noko_formal_harness::interop::registry::tree_digest(registry).unwrap(),
        manifest_digest(&cases["phase_manifests"][phase]["interrupted"]),
        "{phase}: interrupted fixture differs from captured manifest"
    );
}

#[cfg(unix)]
fn run_recovery(
    phase: &str,
    cases: &serde_json::Value,
) -> (
    tempfile::TempDir,
    std::path::PathBuf,
    Result<noko_registry::mutable::MutableBundle, noko_registry::mutable::MutableError>,
) {
    use std::fs;
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("registry");
    restore_interrupted(phase, &registry, cases);
    let snapshots = base.join("snapshots");
    fs::create_dir(&snapshots).unwrap();
    let store = noko_registry::mutable::MutableRegistry::new(registry.clone(), snapshots);
    let result = store.open_pinned_for_execution("absent", "", "", &|_| false);
    (temp, registry, result)
}

#[cfg(unix)]
fn replay_registry_phase(phase: &str) {
    let cases: serde_json::Value =
        serde_json::from_slice(&std::fs::read(fixture_root().join("cases.json")).unwrap()).unwrap();
    let (_temp, registry, result) = run_recovery(phase, &cases);
    if phase == "replacementPublished" {
        let quarantine = match result {
            Err(noko_registry::mutable::MutableError::RielaBackupQuarantined(path)) => path,
            other => panic!("{phase}: {other:?}"),
        };
        assert!(quarantine.join("workflow.json").is_file());
        let store = noko_registry::mutable::MutableRegistry::new(
            registry.clone(),
            registry.parent().unwrap().join("snapshots"),
        );
        assert!(matches!(
            store.open_pinned_for_execution("absent", "", "", &|_| false),
            Err(noko_registry::mutable::MutableError::RielaBackupQuarantined(path)) if path == quarantine
        ));
        return;
    }
    assert!(
        matches!(
            result,
            Err(noko_registry::mutable::MutableError::RevisionChangedBeforeLaunch)
        ),
        "{phase}: recovery failed: {result:?}"
    );
    assert_eq!(
        noko_formal_harness::interop::registry::tree_digest(&registry).unwrap(),
        manifest_digest(&cases["phase_manifests"][phase]["recovered"]),
        "{phase}: recovered tree differs from Riela capture"
    );
}

#[cfg(unix)]
#[test]
fn registry_active_recovery_changes_interrupted_tree_and_is_idempotent() {
    let cases: serde_json::Value =
        serde_json::from_slice(&std::fs::read(fixture_root().join("cases.json")).unwrap()).unwrap();
    for phase in PHASES {
        if phase == "replacementPublished" {
            // This phase retains the unauthenticated backup in quarantine;
            // replay_registry_phase verifies the persistent fail-closed result.
            continue;
        }
        let (_temp, registry, result) = run_recovery(phase, &cases);
        assert!(
            matches!(
                result,
                Err(noko_registry::mutable::MutableError::RevisionChangedBeforeLaunch)
            ),
            "{phase}: {result:?}"
        );
        let recovered = noko_formal_harness::interop::registry::tree_digest(&registry).unwrap();
        assert_ne!(
            recovered,
            manifest_digest(&cases["phase_manifests"][phase]["interrupted"])
        );
        let store = noko_registry::mutable::MutableRegistry::new(
            registry.clone(),
            registry.parent().unwrap().join("snapshots"),
        );
        assert!(matches!(
            store.open_pinned_for_execution("absent", "", "", &|_| false),
            Err(noko_registry::mutable::MutableError::RevisionChangedBeforeLaunch)
        ));
        assert_eq!(
            recovered,
            noko_formal_harness::interop::registry::tree_digest(&registry).unwrap()
        );
    }
}

#[cfg(unix)]
#[test]
fn registry_recovers_prepared() {
    replay_registry_phase("prepared");
}
#[cfg(unix)]
#[test]
fn registry_recovers_moving_original() {
    replay_registry_phase("movingOriginal");
}
#[cfg(unix)]
#[test]
fn registry_recovers_original_backed_up() {
    replay_registry_phase("originalBackedUp");
}
#[cfg(unix)]
#[test]
fn registry_recovers_publishing_replacement() {
    replay_registry_phase("publishingReplacement");
}
#[cfg(unix)]
#[test]
fn registry_recovers_replacement_published() {
    replay_registry_phase("replacementPublished");
}
