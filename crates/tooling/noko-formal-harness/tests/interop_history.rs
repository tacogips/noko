use noko_formal_harness::interop::normalize::{NormalizeConfig, normalize};
use serde_json::json;

#[test]
fn normalization_replaces_volatile_values_and_is_idempotent() {
    let config = NormalizeConfig {
        temporary_paths: &["/tmp/capture-123"],
        hostnames: &["example-host"],
    };
    let source = json!({"z": "/tmp/capture-123/a on example-host", "uuid": "9dce0a76-6904-4ae2-903c-d26c6bd4189b", "at": "2026-12-05T03:04:05Z", "id": "01ARZ3NDEKTSV4RRFFQ69G5FAV"});
    let expected =
        json!({"z": "<TEMP>/a on <HOST>", "uuid": "<UUID>", "at": "<TIMESTAMP>", "id": "<ULID>"});
    assert_eq!(normalize(&source, &config), expected);
    assert_eq!(normalize(&expected, &config), expected);
}

#[test]
fn captured_json_is_normalized_and_leaked_paths_are_detected() {
    use std::{fs, path::Path};

    fn check_json(directory: &Path) {
        for entry in fs::read_dir(directory).unwrap().map(Result::unwrap) {
            let path = entry.path();
            if path.is_dir() {
                check_json(&path);
            } else if path
                .extension()
                .is_some_and(|extension| extension == "json")
                && path.file_name().unwrap() != "manifest.json"
            {
                let value: serde_json::Value =
                    serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
                assert_eq!(
                    normalize(&value, &NormalizeConfig::default()),
                    value,
                    "{}",
                    path.display()
                );
            }
        }
    }

    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/golden/interop");
    for scenario in ["d-history", "e-package"] {
        check_json(&root.join(scenario));
    }
    // Snapshot manifest bytes are authenticated by manifest.sha256 and the
    // bundle digest, so their volatile fields cannot be rewritten in place.
    for path in [
        "/var/folders/ab/cd/T//noko-interop.Ab12Cd34/source",
        "/private/var/folders/ab/cd/T/noko-interop.Ab12Cd34/source",
    ] {
        let leaked = json!({"reference": path});
        assert_ne!(normalize(&leaked, &NormalizeConfig::default()), leaked);
        assert_eq!(
            normalize(&leaked, &NormalizeConfig::default()),
            json!({"reference": "<TEMP>/source"})
        );
    }
}

#[test]
fn captured_history_chunks_and_bundle_digest_replay() {
    use noko_formal_harness::interop::{
        history::replay_chunks,
        provenance::{self, Provenance},
    };
    use noko_registry::wfhistory::{
        chunks::{self, ChunkError, ChunkList},
        inventory::bundle_digest,
        snapshots::BundleSnapshotManifest,
    };
    use std::{fs, path::Path};
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let golden = root.join("testdata/golden/interop");
    let provenance_bytes = fs::read(golden.join("provenance.json")).unwrap();
    let provenance_value: serde_json::Value = serde_json::from_slice(&provenance_bytes).unwrap();
    assert_eq!(
        normalize(&provenance_value, &NormalizeConfig::default()),
        provenance_value
    );
    let provenance: Provenance = serde_json::from_slice(&provenance_bytes).unwrap();
    provenance::verify(&root, &provenance).unwrap();
    let history = golden.join("d-history/history");
    let snapshots: Vec<_> = fs::read_dir(history.join("snapshots"))
        .unwrap()
        .map(Result::unwrap)
        .collect();
    assert!(!snapshots.is_empty(), "no captured snapshots");
    for snapshot in snapshots {
        let directory = snapshot.path();
        let bytes = fs::read(directory.join("manifest.json")).unwrap();
        let expected = fs::read_to_string(directory.join("manifest.sha256")).unwrap();
        assert_eq!(chunks::sha256(&bytes), expected.trim());
        let manifest: BundleSnapshotManifest = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(
            bundle_digest(&manifest.target, &manifest.files).unwrap(),
            manifest.bundle_digest
        );
        for file in &manifest.files {
            let hash = &file.content_digest;
            let object = directory.join("objects/sha256").join(&hash[..2]).join(hash);
            let list: ChunkList = serde_json::from_slice(&fs::read(object).unwrap()).unwrap();
            let decoded = replay_chunks(&list, hash, |chunk| {
                fs::read(
                    history
                        .join("chunks/sha256")
                        .join(&chunk[..2])
                        .join(chunk)
                        .join("data"),
                )
                .map_err(|_| ChunkError)
            })
            .unwrap();
            assert_eq!(decoded.len(), file.byte_count);
        }
    }
}

#[test]
fn provenance_requires_session_capture_script() {
    use noko_formal_harness::interop::provenance::{self, Provenance};
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let bytes = std::fs::read(root.join("testdata/golden/interop/provenance.json")).unwrap();
    let mut capture: Provenance = serde_json::from_slice(&bytes).unwrap();
    provenance::verify(&root, &capture).unwrap();
    capture
        .digests
        .remove("scripts/interop/scenarios/session.sh");
    assert!(provenance::verify(&root, &capture).is_err());
}

#[test]
fn interop_fixtures_do_not_contain_machine_paths() {
    fn check(directory: &std::path::Path) {
        for entry in std::fs::read_dir(directory).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                check(&path);
            } else if path.is_file() {
                let bytes = std::fs::read(&path).unwrap();
                for prefix in [
                    "/var/folders/",
                    "/private/var/folders/",
                    "/Users/",
                    "/home/",
                ] {
                    assert!(
                        !bytes
                            .windows(prefix.len())
                            .any(|window| window == prefix.as_bytes()),
                        "machine path in {}",
                        path.display()
                    );
                }
            }
        }
    }
    let root =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/golden/interop");
    check(&root);
}
