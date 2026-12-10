use std::path::PathBuf;

#[test]
fn payload_release_matches_live_oracle() {
    let config = noko_formal_harness::config::HarnessConfig::from_pairs(
        std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_")),
    )
    .unwrap();
    if !config.live {
        return;
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let oracle = if config.oracle_bin.is_relative() {
        root.join(config.oracle_bin)
    } else {
        config.oracle_bin
    };
    for (direct, payloads, edges) in [
        (vec![], vec![1, 2], vec![(1, 2)]),
        (vec![1], vec![1, 2, 3], vec![(1, 2), (2, 3)]),
        (vec![], vec![1, 2], vec![(1, 2), (2, 1)]),
    ] {
        noko_formal_harness::storediff::session::compare_release(
            &oracle, &direct, &payloads, &edges,
        )
        .unwrap();
    }
}

#[test]
fn family_delete_matches_live_oracle() {
    let config = noko_formal_harness::config::HarnessConfig::from_pairs(
        std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_")),
    )
    .unwrap();
    if !config.live {
        return;
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let oracle = if config.oracle_bin.is_relative() {
        root.join(config.oracle_bin)
    } else {
        config.oracle_bin
    };
    for (family, rows, pinned) in [
        (vec![1], vec![(1, false, None)], vec![]),
        (vec![1], vec![(1, false, None)], vec![1]),
        (vec![1], vec![(1, true, None)], vec![]),
        (vec![1], vec![(1, false, None), (2, false, Some(1))], vec![]),
        (
            vec![1, 2],
            vec![(1, false, None), (2, false, Some(1))],
            vec![],
        ),
    ] {
        noko_formal_harness::storediff::session::compare_family(&oracle, &family, &rows, &pinned)
            .unwrap();
    }
}

#[test]
fn committed_payload_transcripts_replay_without_oracle() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/formal/storediff");
    let data = std::fs::read_to_string(root.join("session.jsonl")).unwrap();
    let manifest: serde_json::Value =
        serde_json::from_slice(&std::fs::read(root.join("session.manifest.json")).unwrap())
            .unwrap();
    assert_eq!(
        manifest["sha256"],
        noko_formal_harness::manifest::sha256(data.as_bytes())
    );
    let transcripts: Vec<
        noko_formal_harness::storediff::transcript::Transcript<
            noko_formal_harness::storediff::session::Op,
        >,
    > = noko_formal_harness::storediff::transcript::read_jsonl(data.as_bytes()).unwrap();
    for transcript in transcripts {
        let mut store = noko_formal_harness::storediff::session::SessionStore::default();
        noko_formal_harness::storediff::transcript::replay(
            &transcript,
            &mut store,
            noko_formal_harness::storediff::catalog::STORES
                .iter()
                .find(|s| s.name == "session")
                .unwrap()
                .divergences,
        )
        .unwrap();
    }
}

#[test]
fn unavailable_discard_authority_preserves_orphan_sidecars() {
    use noko_formal_harness::{
        pool::OraclePool,
        protocol::{OracleReply, OracleRequest},
    };
    use noko_session::store::StoreError;
    use serde_json::json;
    let config = noko_formal_harness::config::HarnessConfig::from_pairs(
        std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_")),
    )
    .unwrap();
    let root = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let root = root.path().canonicalize().unwrap();
    let wal = root.join("runtime-message-log.sqlite-wal");
    let shm = root.join("runtime-message-log.sqlite-shm");
    std::fs::write(&wal, b"wal retained").unwrap();
    std::fs::write(&shm, b"shm retained").unwrap();
    assert!(matches!(
        noko_store_sqlite::schema::open(&root),
        Err(StoreError::OrphanSidecarsPresent { .. })
    ));
    assert_eq!(std::fs::read(&wal).unwrap(), b"wal retained");
    assert_eq!(std::fs::read(&shm).unwrap(), b"shm retained");
    if !config.live {
        return;
    }
    let workspace = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let oracle = if config.oracle_bin.is_relative() {
        workspace.join(config.oracle_bin)
    } else {
        config.oracle_bin
    };
    let pool = OraclePool::new(oracle, vec![], 1, std::time::Duration::from_secs(30)).unwrap();
    let files = json!({"mainDbPresent":false,"walPresent":true,"shmPresent":true,"walCommittedIntact":false});
    let faults = json!({"mainUnlinkFails":false,"walUnlinkFails":false,"shmUnlinkFails":false});
    let request = OracleRequest {
        id: 0,
        module: "Core.SessionStore".into(),
        function: "reopenOrphanSidecars".into(),
        args: json!({"exclusiveDirectoryControl":false,"holdsLock":false,"privateRoot":true,"sidecarsVerified":false,"files":files,"faults":faults}),
    };
    match pool.request(&request).unwrap() {
        OracleReply::Ok { result, .. } => {
            assert_eq!(result, json!([{"kind":"noOp","fields":{}}, files]))
        }
        OracleReply::Err { error, .. } => panic!("oracle: {error}"),
    }
}
