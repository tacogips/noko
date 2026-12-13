//! Recovery authority gate tests for the workflow catalog.
use super::*;

#[test]
fn recovery_authority_gate_is_non_mutating_and_replays_idempotently() {
    let (_dir_a, db_a, store_a) = open_temp_db("db-a.sqlite");
    let auth_a = read_catalog_authority(&store_a).unwrap();
    let binding_a = RecoveryAuthorityBinding {
        target_db_path: canonical_db_path(&db_a),
        target_db_authority_id: auth_a.clone(),
    };

    let owner = PackageOwner {
        scope: PackageScope::User,
        store_root: "/home/u/.noko".into(),
        package_name: "pkg".into(),
        package_version: Some("1.0.0".into()),
    };
    let assets = vec![
        WorkflowAsset::dir("image"),
        WorkflowAsset::file("scripts/run.sh", b"#!/bin/sh\necho hi\n".to_vec(), true),
    ];
    let lock1 = "a".repeat(64);
    let prep = preflight_claim_and_stage_batch(
        &store_a,
        PackageSyncOperation::Install { overwrite: false },
        &owner,
        &lock1,
        &[admit_sample("pkg-wf", &assets)],
        None,
    )
    .unwrap();
    assert_eq!(prep.target_db_authority_id, auth_a);

    // Claim blocks concurrent user registration of `pkg-wf`.
    assert!(matches!(
        register_user_workflow(&store_a, &admit_sample("pkg-wf", &[]), false),
        Err(WorkflowCatalogError::WorkflowIdClaimed { .. })
    ));

    // (1) Missing wrong-path target B -> DatabaseAuthorityMismatch; path B stays absent.
    let dir_missing = TempDir::new().unwrap();
    let missing_b = dir_missing.path().join("nonexistent-dir").join("b.sqlite");
    assert!(matches!(
        verify_recovery_authority_non_mutating(&missing_b, &binding_a),
        Err(WorkflowCatalogError::DatabaseAuthorityMismatch(_))
    ));
    assert!(!missing_b.exists());
    assert!(!missing_b.parent().unwrap().exists());

    // (2) Same-UUID backup copied to path B -> rejected before SQLite open.
    let dir_b = TempDir::new().unwrap();
    fs::set_permissions(dir_b.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let backup_b = dir_b.path().join("backup-b.sqlite");
    fs::copy(&db_a, &backup_b).unwrap();
    fs::set_permissions(&backup_b, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(matches!(
        verify_recovery_authority_non_mutating(&backup_b, &binding_a),
        Err(WorkflowCatalogError::DatabaseAuthorityMismatch(_))
    ));

    // (3) Gen-14 replacement at A's original path -> rejected byte-for-byte untouched with zero sidecars.
    let dir_g14 = TempDir::new().unwrap();
    fs::set_permissions(dir_g14.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let g14_path = dir_g14.path().join("db-g14.sqlite");
    {
        let conn = crate::test_db::TestDb::open(&g14_path).unwrap();
        conn.pragma_update(None, "user_version", 14_u32).unwrap();
    }
    fs::set_permissions(&g14_path, fs::Permissions::from_mode(0o600)).unwrap();
    let before_bytes = fs::read(&g14_path).unwrap();
    let listing = || -> Vec<(std::ffi::OsString, u64)> {
        let mut entries: Vec<_> = fs::read_dir(dir_g14.path())
            .unwrap()
            .map(|e| {
                let e = e.unwrap();
                (e.file_name(), e.metadata().unwrap().len())
            })
            .collect();
        entries.sort();
        entries
    };
    let before_listing = listing();
    let binding_g14 = RecoveryAuthorityBinding {
        target_db_path: canonical_db_path(&g14_path),
        target_db_authority_id: auth_a.clone(),
    };
    assert!(matches!(
        verify_recovery_authority_non_mutating(&g14_path, &binding_g14),
        Err(WorkflowCatalogError::DatabaseAuthorityMismatch(_))
    ));
    assert_eq!(fs::read(&g14_path).unwrap(), before_bytes);
    // Turso leaves the fixture's own `-wal`/`-tshm`; verification adds or grows nothing.
    assert_eq!(listing(), before_listing);
    assert!(!dir_g14.path().join("db-g14.sqlite-shm").exists());
    assert!(!dir_g14.path().join(".noko").exists());

    // (4) Genuine gen-15 Database A -> succeeds, replays verbatim, and is idempotent on replay.
    let dev_ino = verify_recovery_authority_non_mutating(&db_a, &binding_a).unwrap();
    assert_ne!(dev_ino.1, 0);
    assert!(
        replay_staged_sync_batch(&db_a, &binding_a, &prep.sync_tx_id, &prep.intent_digest).unwrap()
    );
    // Exact-intent replay is suppressed idempotently.
    assert!(
        !replay_staged_sync_batch(&db_a, &binding_a, &prep.sync_tx_id, &prep.intent_digest)
            .unwrap()
    );

    let loaded = lookup_visible_workflow(&store_a, "pkg-wf", &CallerVisibility::default())
        .unwrap()
        .unwrap();
    assert_eq!(loaded.source_kind, WorkflowSourceKind::Package);
    let loaded_assets = read_workflow_assets(&store_a, "pkg-wf", loaded.revision).unwrap();
    assert_eq!(loaded_assets.len(), 2);

    // Unchanged-lock update with a NEW sync_tx_id MUST NOT be suppressed by lock_digest alone.
    let updated_wf = admit_workflow(
        &pretty_def_with_spaces("pkg-wf"),
        "{}",
        &assets,
        &ValidationContext {
            catalog: &PluginCatalog::default(),
            actions: &[],
        },
    )
    .unwrap();
    let prep2 = preflight_claim_and_stage_batch(
        &store_a,
        PackageSyncOperation::Update,
        &owner,
        &lock1, // identical lock_digest!
        &[updated_wf],
        None,
    )
    .unwrap();
    assert!(
        replay_staged_sync_batch(&db_a, &binding_a, &prep2.sync_tx_id, &prep2.intent_digest)
            .unwrap()
    );
    let loaded2 = lookup_visible_workflow(&store_a, "pkg-wf", &CallerVisibility::default())
        .unwrap()
        .unwrap();
    assert_eq!(loaded2.revision, 2);

    // Test rollback_staged_sync_batch cleans claims & staged batch.
    let prep3 = preflight_claim_and_stage_batch(
        &store_a,
        PackageSyncOperation::Update,
        &owner,
        &"b".repeat(64),
        &[admit_sample("pkg-wf", &[])],
        None,
    )
    .unwrap();
    rollback_staged_sync_batch(&db_a, &binding_a, &prep3.sync_tx_id).unwrap();

    // Test orphan claim cleanup helpers.
    let prep4 = preflight_claim_and_stage_batch(
        &store_a,
        PackageSyncOperation::Update,
        &owner,
        &"c".repeat(64),
        &[admit_sample("pkg-wf", &[])],
        None,
    )
    .unwrap();
    assert_eq!(
        cleanup_single_orphaned_claim(&store_a, &prep4.sync_tx_id).unwrap(),
        1
    );
    let _prep5 = preflight_claim_and_stage_batch(
        &store_a,
        PackageSyncOperation::Update,
        &owner,
        &"d".repeat(64),
        &[admit_sample("pkg-wf", &[])],
        None,
    )
    .unwrap();
    assert_eq!(
        cleanup_orphaned_claims_for_store(&store_a, PackageScope::User, "/home/u/.noko").unwrap(),
        1
    );
}
