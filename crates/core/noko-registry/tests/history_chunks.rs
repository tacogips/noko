use noko_registry::wfhistory::chunks::{ChunkError, FORMAT, decode, encode, sha256};
use ring::digest::{SHA256, digest};
use std::collections::HashMap;

#[test]
fn history_chunk_codec_reference() {
    let mut bytes = vec![0; 16384];
    for counter in 0u32..1024 {
        bytes.extend_from_slice(digest(&SHA256, &counter.to_be_bytes()).as_ref());
    }
    assert_eq!(
        sha256(&bytes),
        "4421ecf9d278ad70b739a7df9cdc9b35d78fe93ed3530250bd4ec90fc11116ab"
    );
    let (list, chunks) = encode(&bytes);
    assert_eq!(list.format, FORMAT);
    assert_eq!(list.byte_count, 49152);
    assert_eq!(
        chunks.iter().map(|chunk| chunk.len()).collect::<Vec<_>>(),
        [16384, 9827, 2461, 10204, 3276, 7000]
    );
    assert_eq!(
        list.chunks,
        [
            "4fe7b59af6de3b665b67788cc2f99892ab827efae3a467342b3bb4e3bc8e5bfe",
            "fa7d85ebc0b0e00a5adf63399225858b494521c2b2c89d1fcbf23809a2853382",
            "dbfb898f27efa6aa1116ce19bfdf66556a8ec1ec016501d5462578f3894b2708",
            "b28417a81714f761a2d7302db200279d002829f8a2918132663c6f63cfb19207",
            "3ba6416428b8a5eac48177060754090e79e530bd79498ed6994dec930b5c012e",
            "6b1cf9abf8fd75ab1d9269db5cdc61097509ad81a3087c1702a5896c95e1b364",
        ]
    );
    let mut store: HashMap<_, _> = list
        .chunks
        .iter()
        .cloned()
        .zip(chunks.iter().map(|c| c.to_vec()))
        .collect();
    let expected = sha256(&bytes);
    assert_eq!(
        decode(&list, &expected, |key| store
            .get(key)
            .cloned()
            .ok_or(ChunkError))
        .unwrap(),
        bytes
    );
    store.get_mut(&list.chunks[0]).unwrap()[0] = 1;
    let corrupt = store[&list.chunks[0]].clone();
    assert!(
        decode(&list, &expected, |key| store
            .get(key)
            .cloned()
            .ok_or(ChunkError))
        .is_err()
    );
    assert_eq!(store[&list.chunks[0]], corrupt);
}

#[test]
fn history_chunks_reference() {
    use noko_registry::wfhistory::snapshots::SnapshotStore;
    use std::os::unix::fs::PermissionsExt;
    let temp = tempfile::tempdir().unwrap();
    let scope = temp.path().canonicalize().unwrap();
    let history = scope.join("history");
    let ownership = scope.join("ownership");
    std::fs::create_dir(&history).unwrap();
    std::fs::create_dir(&ownership).unwrap();
    let store = SnapshotStore::open(&scope, &history, &ownership).unwrap();
    let mut bytes = vec![0; 16384];
    for counter in 0u32..1024 {
        bytes.extend_from_slice(digest(&SHA256, &counter.to_be_bytes()).as_ref());
    }
    use noko_fsafe::Root;
    use noko_registry::wfhistory::{
        identity::{BundleIdentity, HistoryScope, HistorySourceKind},
        inventory::inventory,
    };
    std::fs::write(
        ownership.join("workflow.json"),
        r#"{"scriptPath":"fixture"}"#,
    )
    .unwrap();
    std::fs::write(ownership.join("fixture"), &bytes).unwrap();
    let target = BundleIdentity {
        workflow_id: "owner".into(),
        source_scope: HistoryScope::Project,
        source_kind: HistorySourceKind::AuthoredWorkflow,
        workflow_directory: ownership.to_str().unwrap().into(),
        ownership_root: ownership.to_str().unwrap().into(),
        package_directory: None,
        package_name: None,
        package_version: None,
        workflow_contract_version: None,
        source_mutable: true,
    };
    let root = Root::open(&ownership, true, None).unwrap();
    let captured = inventory(target.clone(), &root).unwrap();
    let manifest = store
        .publish_bundle("first", &captured, chrono::Utc::now())
        .unwrap();
    let object = history.join(format!(
        "snapshots/first/objects/sha256/{}/{}",
        &sha256(&bytes)[..2],
        sha256(&bytes)
    ));
    let descriptor: noko_registry::wfhistory::chunks::ChunkList =
        serde_json::from_slice(&std::fs::read(object).unwrap()).unwrap();
    let expected = [
        "4fe7b59af6de3b665b67788cc2f99892ab827efae3a467342b3bb4e3bc8e5bfe",
        "fa7d85ebc0b0e00a5adf63399225858b494521c2b2c89d1fcbf23809a2853382",
        "dbfb898f27efa6aa1116ce19bfdf66556a8ec1ec016501d5462578f3894b2708",
        "b28417a81714f761a2d7302db200279d002829f8a2918132663c6f63cfb19207",
        "3ba6416428b8a5eac48177060754090e79e530bd79498ed6994dec930b5c012e",
        "6b1cf9abf8fd75ab1d9269db5cdc61097509ad81a3087c1702a5896c95e1b364",
    ];
    assert_eq!(descriptor.format, FORMAT);
    assert_eq!(descriptor.byte_count, 49152);
    assert_eq!(descriptor.chunks, expected);
    for (hash, length) in expected.iter().zip([16384, 9827, 2461, 10204, 3276, 7000]) {
        let path = history.join(format!("chunks/sha256/{}/{hash}/data", &hash[..2]));
        let data = std::fs::read(&path).unwrap();
        assert_eq!(data.len(), length);
        assert_eq!(sha256(&data), *hash);
        assert_eq!(
            std::fs::metadata(path).unwrap().permissions().mode() & 0o777,
            0o444
        );
    }
    let (persisted, files) = store.read_bundle("first", &target).unwrap();
    assert_eq!(persisted, manifest);
    let reconstructed = &files
        .iter()
        .find(|f| f.metadata.relative_path == "fixture")
        .unwrap()
        .bytes;
    assert_eq!(reconstructed, &bytes);
    assert_eq!(
        sha256(reconstructed),
        "4421ecf9d278ad70b739a7df9cdc9b35d78fe93ed3530250bd4ec90fc11116ab"
    );
    let chunk = history.join(format!(
        "chunks/sha256/{}/{}/data",
        &expected[0][..2],
        expected[0]
    ));
    std::fs::set_permissions(&chunk, std::fs::Permissions::from_mode(0o644)).unwrap();
    std::fs::write(&chunk, b"corrupt").unwrap();
    std::fs::set_permissions(&chunk, std::fs::Permissions::from_mode(0o444)).unwrap();
    assert!(
        store
            .publish_bundle("second", &captured, chrono::Utc::now())
            .is_err()
    );
    assert!(store.read_bundle("first", &target).is_err());
    assert_eq!(std::fs::read(chunk).unwrap(), b"corrupt");
}

#[test]
fn history_publish_rejects_nonprivate_parents_without_blocking_reads() {
    use noko_registry::wfhistory::snapshots::SnapshotStore;
    use std::os::unix::fs::PermissionsExt;

    let temp = tempfile::tempdir().unwrap();
    let scope = temp.path().canonicalize().unwrap();
    let history = scope.join("history");
    let ownership = scope.join("ownership");
    std::fs::create_dir(&history).unwrap();
    std::fs::create_dir(&ownership).unwrap();
    let store = SnapshotStore::open(&scope, &history, &ownership).unwrap();
    let bytes = b"private publication";
    let manifest = store.publish("first", "owner", "workflow", bytes).unwrap();
    let snapshots = history.join("snapshots");
    std::fs::set_permissions(&snapshots, std::fs::Permissions::from_mode(0o755)).unwrap();
    assert!(store.publish("second", "owner", "workflow", bytes).is_err());
    assert_eq!(
        std::fs::metadata(&snapshots).unwrap().permissions().mode() & 0o777,
        0o755
    );
    assert_eq!(store.read("first", "owner").unwrap().1, bytes);
    std::fs::set_permissions(&snapshots, std::fs::Permissions::from_mode(0o700)).unwrap();

    let shard = history.join(format!(
        "chunks/sha256/{}",
        &manifest.content.chunks[0][..2]
    ));
    std::fs::set_permissions(&shard, std::fs::Permissions::from_mode(0o755)).unwrap();
    assert!(store.publish("second", "owner", "workflow", bytes).is_err());
    assert_eq!(
        std::fs::metadata(&shard).unwrap().permissions().mode() & 0o777,
        0o755
    );
    assert_eq!(store.read("first", "owner").unwrap().1, bytes);
    assert!(!snapshots.join("second").exists());
}
