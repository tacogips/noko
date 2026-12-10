use noko_pkg::{
    integrity::inspect_package,
    lockfile::LockFile,
    package_store::{StoreConfig, read_consistent},
};
use std::{collections::BTreeMap, fs, path::Path};

fn files(root: &Path) -> BTreeMap<String, Vec<u8>> {
    fn walk(base: &Path, dir: &Path, result: &mut BTreeMap<String, Vec<u8>>) {
        for entry in fs::read_dir(dir).unwrap().map(Result::unwrap) {
            let path = entry.path();
            if path.is_dir() {
                walk(base, &path, result);
            } else {
                result.insert(
                    path.strip_prefix(base)
                        .unwrap()
                        .to_string_lossy()
                        .into_owned(),
                    fs::read(&path).unwrap(),
                );
            }
        }
    }
    let mut result = BTreeMap::new();
    walk(root, root, &mut result);
    result
}

#[test]
fn legacy_locks_use_fallback_and_captured_packages_inspect() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/golden/interop/e-package")
        .canonicalize()
        .unwrap();
    for scenario in ["single", "dependency", "archive"] {
        let fixture = root.join(scenario);
        let bytes = fs::read(fixture.join("riela-lock.json")).unwrap();
        let json: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(
            noko_formal_harness::interop::normalize::normalize(&json, &Default::default()),
            json
        );
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let scope = base.join("scope");
        fs::create_dir_all(scope.join("packages")).unwrap();
        fs::write(scope.join("packages/.packages.lock"), b"").unwrap();
        fs::write(base.join("riela-lock.json"), &bytes).unwrap();
        let config = StoreConfig::with_lockfile_root(scope, base);
        let lock: LockFile = read_consistent(
            &config,
            false,
            |_, _| unreachable!(),
            |_, _, snapshot| {
                assert_eq!(snapshot.selected_name, Some("riela-lock.json"));
                snapshot.decoded_or_default()
            },
        )
        .unwrap();
        assert!(!lock.packages.is_empty());
        for (name, entry) in lock.packages {
            let package = fixture.join("installed").join(&name);
            let inspection = inspect_package(&package).unwrap();
            assert!(
                noko_formal_harness::interop::package::verify_package(&bytes, &name, &package)
                    .is_err()
            );
            let mut pinned = json.clone();
            pinned["packages"][&name]["integrity"] = serde_json::json!({
                "algorithm": "sha256",
                "format": noko_pkg::manifest::INTEGRITY_FORMAT,
                "digest": inspection.digest(),
            });
            let pinned_bytes = serde_json::to_vec(&pinned).unwrap();
            noko_formal_harness::interop::package::verify_package(&pinned_bytes, &name, &package)
                .unwrap();
            assert_eq!(inspection.declared_checksum_matches(), Some(true));
            let (_, manifest) = inspection.manifests().workflow.as_ref().unwrap();
            assert_eq!(entry.checksum, manifest.checksum);
            assert_eq!(entry.checksum_algorithm, manifest.checksum_algorithm);
            // Legacy MD5 is advisory, and cannot be promoted to a trusted SHA-256 pin.
            assert!(entry.trusted_digest().is_err());
            let stage = tempfile::tempdir().unwrap();
            let materialized = if scenario == "archive" {
                noko_pkg::materialize::archive(
                    &fixture.join("source.rielapkg"),
                    stage.path(),
                    None,
                    None,
                )
                .unwrap()
            } else {
                let source = match (scenario, name.as_str()) {
                    ("single", _) => root.join("source"),
                    ("dependency", "interop-dep") => fixture.join("dep-source"),
                    ("dependency", "interop-parent") => fixture.join("parent-source"),
                    _ => panic!("unexpected package: {name}"),
                };
                noko_pkg::materialize::source(&source, stage.path(), None).unwrap()
            };
            assert_eq!(files(&package), files(materialized.root()));
        }
    }
}
