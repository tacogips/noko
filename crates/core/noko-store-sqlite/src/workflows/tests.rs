//! Comprehensive unit and integration tests for the generation-15 SQLite workflow catalog.
#![forbid(unsafe_code)]

use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

use noko_workflow::plugin::{PluginCatalog, ValidationContext};
use rusqlite::{Connection, params};
use serde_json::json;
use tempfile::TempDir;

use crate::{
    SqliteStore, definition_history,
    policy::CURRENT_GENERATION,
    schema::{open_db_file, open_db_file_strict_read_only},
    workflows::{
        AdmittedWorkflow, AssetKind, CallerVisibility, PackageOwner, PackageScope,
        PackageSyncOperation, RecoveryAuthorityBinding, WorkflowAsset, WorkflowCatalogError,
        WorkflowListFilter, WorkflowSourceKind, admit_workflow, cleanup_orphaned_claims_for_store,
        cleanup_single_orphaned_claim, delete_user_workflow, import_user_workflows_atomic,
        is_compact_json, list_visible_workflows, lookup_visible_workflow,
        lookup_with_ephemeral_overlay, model, populate_ephemeral_workflows,
        preflight_claim_and_stage_batch, read_assets_with_ephemeral_overlay,
        read_catalog_authority, read_package_sync_state, read_workflow_assets,
        reconcile_verified_store_sync, register_user_workflow, replay_staged_sync_batch,
        rollback_staged_sync_batch, set_workflow_active, update_user_workflow,
        verify_recovery_authority_non_mutating,
    },
};

fn default_ctx() -> (
    PluginCatalog,
    Vec<noko_workflow::plugin::ResolvedPluginAction>,
) {
    (PluginCatalog::default(), Vec::new())
}

fn valid_def(id: &str) -> String {
    format!(
        r#"{{"id":"{id}","nodes":[{{"id":"n","kind":"agent"}}],"steps":[{{"id":"s","nodeId":"n"}}]}}"#
    )
}

fn pretty_def_with_spaces(id: &str) -> String {
    format!(
        "{{\n  \"id\": \"{id}\",\n  \"description\": \"hello   world\",\n  \"nodes\": [\n    {{ \"id\": \"n\", \"kind\": \"agent\" }}\n  ],\n  \"steps\": [\n    {{ \"id\": \"s\", \"nodeId\": \"n\" }}\n  ]\n}}"
    )
}

fn open_temp_db(name: &str) -> (TempDir, PathBuf, SqliteStore) {
    let dir = TempDir::new().unwrap();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let db_path = dir.path().join(name);
    let db = open_db_file(&db_path).unwrap();
    (dir, db_path, SqliteStore::from_database(db))
}

fn canonical_db_path(path: &Path) -> PathBuf {
    fs::canonicalize(path.parent().unwrap())
        .unwrap()
        .join(path.file_name().unwrap())
}

fn admit_sample(id: &str, assets: &[WorkflowAsset]) -> AdmittedWorkflow {
    let (catalog, actions) = default_ctx();
    let ctx = ValidationContext {
        catalog: &catalog,
        actions: &actions,
    };
    admit_workflow(&valid_def(id), "{}", assets, &ctx).unwrap()
}

#[test]
fn gen14_migrates_to_gen15_and_preserves_catalog_authority() {
    let dir = TempDir::new().unwrap();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let db_path = dir.path().join("custom-noko.sqlite");

    // Seed a gen-14 database with PRAGMA user_version = 14.
    {
        let conn = Connection::open(&db_path).unwrap();
        conn.pragma_update(None, "user_version", 14_u32).unwrap();
        conn.execute_batch(crate::session::SCHEMA).unwrap();
    }
    fs::set_permissions(&db_path, fs::Permissions::from_mode(0o600)).unwrap();

    let first_authority = {
        let db = open_db_file(&db_path).unwrap();
        assert_eq!(db.user_version().unwrap(), CURRENT_GENERATION);
        let store = SqliteStore::from_database(db);
        read_catalog_authority(&store).unwrap()
    };
    assert_eq!(first_authority.len(), 36);

    // Reopen preserves the exact immutable authority_id.
    let second_authority = {
        let db = open_db_file(&db_path).unwrap();
        let store = SqliteStore::from_database(db);
        read_catalog_authority(&store).unwrap()
    };
    assert_eq!(first_authority, second_authority);
}

#[test]
fn ddl_rejects_invalid_workflow_and_asset_shapes_and_accepts_valid_edge_cases() {
    let conn = Connection::open_in_memory().unwrap();
    conn.execute_batch("PRAGMA foreign_keys = ON;").unwrap();
    conn.execute_batch(crate::workflows::SCHEMA).unwrap();

    let d64 = "a".repeat(64);
    let upper_d64 = "A".repeat(64);
    let long_id = "a".repeat(129);
    let nul_id = "a\0b";
    let nul_root = "/tmp/a\0b";
    let nul_pkg = "pkg\0name";

    type BadWorkflowRow<'a> = (
        &'a str,
        &'a str,
        &'a str,
        &'a str,
        &'a str,
        Option<&'a str>,
        Option<&'a str>,
        Option<&'a str>,
        Option<&'a str>,
    );
    // 19 invalid workflows shapes.
    let bad_workflows: Vec<BadWorkflowRow<'_>> = vec![
        ("", "{}", "{}", &d64, "user", None, None, None, None),
        (&long_id, "{}", "{}", &d64, "user", None, None, None, None),
        ("café", "{}", "{}", &d64, "user", None, None, None, None),
        (nul_id, "{}", "{}", &d64, "user", None, None, None, None),
        ("-bad", "{}", "{}", &d64, "user", None, None, None, None),
        ("bad..id", "{}", "{}", &d64, "user", None, None, None, None),
        ("bad/id", "{}", "{}", &d64, "user", None, None, None, None),
        ("ok1", "[]", "{}", &d64, "user", None, None, None, None),
        ("ok2", "{bad", "{}", &d64, "user", None, None, None, None),
        ("ok3", "{}", "[]", &d64, "user", None, None, None, None),
        ("ok4", "{}", "{bad", &d64, "user", None, None, None, None),
        ("ok5", "{}", "{}", "short", "user", None, None, None, None),
        (
            "ok6", "{}", "{}", &upper_d64, "user", None, None, None, None,
        ),
        ("ok7", "{}", "{}", &d64, "other", None, None, None, None),
        (
            "ok8",
            "{}",
            "{}",
            &d64,
            "user",
            Some("user"),
            None,
            None,
            None,
        ),
        (
            "ok9",
            "{}",
            "{}",
            &d64,
            "package",
            None,
            Some("/a"),
            Some("p"),
            None,
        ),
        (
            "ok10",
            "{}",
            "{}",
            &d64,
            "package",
            Some("user"),
            Some("rel/path"),
            Some("p"),
            None,
        ),
        (
            "ok11",
            "{}",
            "{}",
            &d64,
            "package",
            Some("user"),
            Some(nul_root),
            Some("p"),
            None,
        ),
        (
            "ok12",
            "{}",
            "{}",
            &d64,
            "package",
            Some("user"),
            Some("/a"),
            Some(nul_pkg),
            None,
        ),
    ];
    assert_eq!(bad_workflows.len(), 19);
    for (idx, row) in bad_workflows.iter().enumerate() {
        let res = conn.execute(
            "INSERT INTO workflows(id,definition_json,payloads_json,digest,source_kind,source_scope,source_store_root,source_package,source_package_version,active,revision,created_at,updated_at)
             VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,1,1,'2026-01-01T00:00:00Z','2026-01-01T00:00:00Z')",
            params![row.0, row.1, row.2, row.3, row.4, row.5, row.6, row.7, row.8],
        );
        assert!(
            res.is_err(),
            "expected invalid workflow case #{idx} to fail"
        );
    }

    // Insert one valid workflow to test workflow_assets constraints.
    conn.execute(
        "INSERT INTO workflows(id,definition_json,payloads_json,digest,source_kind,active,revision,created_at,updated_at)
         VALUES('wf-1','{}','{}',?1,'user',1,1,'2026-01-01T00:00:00Z','2026-01-01T00:00:00Z')",
        [&d64],
    )
    .unwrap();

    type BadAssetRow<'a> = (&'a str, &'a str, i64, Option<&'a str>, Option<&'a [u8]>);
    // 15 invalid workflow_assets shapes.
    let bad_assets: Vec<BadAssetRow<'_>> = vec![
        ("", "file", 0, Some(&d64), Some(b"x")),
        ("/leading", "file", 0, Some(&d64), Some(b"x")),
        ("trailing/", "file", 0, Some(&d64), Some(b"x")),
        ("a//b", "file", 0, Some(&d64), Some(b"x")),
        ("a\\b", "file", 0, Some(&d64), Some(b"x")),
        ("a\0b", "file", 0, Some(&d64), Some(b"x")),
        (".", "dir", 0, None, None),
        ("..", "dir", 0, None, None),
        ("a/./b", "file", 0, Some(&d64), Some(b"x")),
        ("a/../b", "file", 0, Some(&d64), Some(b"x")),
        ("empty-dir", "dir", 0, None, Some(b"nope")),
        ("empty-dir", "dir", 0, Some(&d64), None),
        ("empty-dir", "dir", 1, None, None),
        ("file.txt", "file", 0, None, Some(b"x")),
        ("file.txt", "file", 0, Some(&d64), None),
    ];
    assert_eq!(bad_assets.len(), 15);
    for (idx, a) in bad_assets.iter().enumerate() {
        let res = conn.execute(
            "INSERT INTO workflow_assets(workflow_id,revision,relative_path,asset_kind,is_executable,sha256,content)
             VALUES('wf-1',1,?1,?2,?3,?4,?5)",
            params![a.0, a.1, a.2, a.3, a.4],
        );
        assert!(res.is_err(), "expected invalid asset case #{idx} to fail");
    }

    // Valid edge cases: empty dir `image` and `app..data/input.txt`.
    conn.execute(
        "INSERT INTO workflow_assets(workflow_id,revision,relative_path,asset_kind,is_executable,sha256,content)
         VALUES('wf-1',1,'image','dir',0,NULL,NULL)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO workflow_assets(workflow_id,revision,relative_path,asset_kind,is_executable,sha256,content)
         VALUES('wf-1',1,'app..data/input.txt','file',0,?1,?2)",
        params![&d64, b"hello".as_slice()],
    )
    .unwrap();
}

#[test]
fn admit_workflow_compacts_valid_pretty_json_and_rejects_invalid_payloads_atomically() {
    let (_dir, _path, store) = open_temp_db("admit.sqlite");
    let (catalog, actions) = default_ctx();
    let ctx = ValidationContext {
        catalog: &catalog,
        actions: &actions,
    };

    let assets = vec![
        WorkflowAsset::dir("image"),
        WorkflowAsset::file("app..data/input.txt", b"payload-data".to_vec(), false),
    ];
    let admitted = admit_workflow(&pretty_def_with_spaces("demo"), "{ }", &assets, &ctx).unwrap();
    assert!(is_compact_json(&admitted.definition_json));
    assert!(is_compact_json(&admitted.payloads_json));
    assert!(admitted.definition_json.contains("hello   world"));
    assert_eq!(admitted.assets.len(), 2);

    let saved = register_user_workflow(&store, &admitted, false).unwrap();
    assert_eq!(saved.revision, 1);
    let stored_assets = read_workflow_assets(&store, "demo", 1).unwrap();
    assert_eq!(stored_assets.len(), 2);
    assert_eq!(stored_assets[0].relative_path, "app..data/input.txt");
    assert_eq!(stored_assets[0].kind, AssetKind::File);
    assert_eq!(stored_assets[1].relative_path, "image");
    assert_eq!(stored_assets[1].kind, AssetKind::Dir);

    // Reject malformed text, unknown node payload ID, and unsupported "provider" field.
    assert!(matches!(
        admit_workflow("x", "{}", &[], &ctx),
        Err(WorkflowCatalogError::InvalidJson(_))
    ));
    assert!(matches!(
        admit_workflow("{bad}", "{}", &[], &ctx),
        Err(WorkflowCatalogError::InvalidJson(_))
    ));
    assert!(matches!(
        admit_workflow(&valid_def("demo"), r#"{"missing":{}}"#, &[], &ctx),
        Err(WorkflowCatalogError::ValidationFailed(_))
    ));
    assert!(matches!(
        admit_workflow(
            &valid_def("demo"),
            r#"{"n":{"provider":"openai"}}"#,
            &[],
            &ctx
        ),
        Err(WorkflowCatalogError::ValidationFailed(_))
    ));

    // Prior row remains untouched.
    let after = lookup_visible_workflow(&store, "demo", &CallerVisibility::default())
        .unwrap()
        .unwrap();
    assert_eq!(after.digest, saved.digest);
    assert_eq!(after.revision, 1);
}

#[test]
fn user_crud_atomic_import_and_active_toggle() {
    let (_dir, _path, store) = open_temp_db("crud.sqlite");
    let wf1 = admit_sample("wf-alpha", &[]);
    let wf2 = admit_sample("wf-beta", &[]);

    let imported =
        import_user_workflows_atomic(&store, &[wf1.clone(), wf2.clone()], false).unwrap();
    assert_eq!(imported.len(), 2);

    // Duplicate in second atomic batch rolls back the entire batch.
    let wf3 = admit_sample("wf-gamma", &[]);
    let err = import_user_workflows_atomic(&store, &[wf3, wf1.clone()], false).unwrap_err();
    assert!(matches!(
        err,
        WorkflowCatalogError::WorkflowAlreadyExists { .. }
    ));
    assert!(
        lookup_visible_workflow(&store, "wf-gamma", &CallerVisibility::default())
            .unwrap()
            .is_none()
    );

    // Revision check on update.
    let updated = update_user_workflow(&store, &wf1, Some(1)).unwrap();
    assert_eq!(updated.revision, 2);
    assert!(matches!(
        update_user_workflow(&store, &wf1, Some(1)),
        Err(WorkflowCatalogError::RevisionMismatch {
            expected: 1,
            actual: 2,
            ..
        })
    ));

    // Deactivate & filter.
    let deactivated =
        set_workflow_active(&store, "wf-alpha", false, &CallerVisibility::default()).unwrap();
    assert!(!deactivated.active);
    let active_only = list_visible_workflows(
        &store,
        &WorkflowListFilter {
            active: Some(true),
            ..WorkflowListFilter::default()
        },
    )
    .unwrap();
    assert_eq!(active_only.len(), 1);
    assert_eq!(active_only[0].id, "wf-beta");

    // Delete user workflow.
    delete_user_workflow(&store, "wf-beta").unwrap();
    assert!(
        lookup_visible_workflow(&store, "wf-beta", &CallerVisibility::default())
            .unwrap()
            .is_none()
    );
}

#[test]
fn project_a_vs_project_b_isolation_and_visibility() {
    let (_dir, db_path, store) = open_temp_db("isolation.sqlite");
    let authority = read_catalog_authority(&store).unwrap();
    let binding = RecoveryAuthorityBinding {
        target_db_path: canonical_db_path(&db_path),
        target_db_authority_id: authority,
    };

    let owner_a = PackageOwner {
        scope: PackageScope::Project,
        store_root: "/projects/alpha/.noko".into(),
        package_name: "demo".into(),
        package_version: Some("1.0.0".into()),
    };
    let owner_b = PackageOwner {
        scope: PackageScope::Project,
        store_root: "/projects/beta/.noko".into(),
        package_name: "demo".into(),
        package_version: Some("1.0.0".into()),
    };
    let owner_user_pkg = PackageOwner {
        scope: PackageScope::User,
        store_root: "/home/u/.noko".into(),
        package_name: "shared".into(),
        package_version: Some("1.0.0".into()),
    };
    let lock_a = "1".repeat(64);
    let lock_b = "2".repeat(64);
    let lock_u = "3".repeat(64);

    // Install user workflow, user-scope package, Project A package `demo`, Project B package `demo`.
    register_user_workflow(&store, &admit_sample("user-wf", &[]), false).unwrap();

    let prep_u = preflight_claim_and_stage_batch(
        &store,
        PackageSyncOperation::Install { overwrite: false },
        &owner_user_pkg,
        &lock_u,
        &[admit_sample("u-wf", &[])],
        None,
    )
    .unwrap();
    assert!(
        replay_staged_sync_batch(
            &db_path,
            &binding,
            &prep_u.sync_tx_id,
            &prep_u.intent_digest
        )
        .unwrap()
    );

    let prep_a = preflight_claim_and_stage_batch(
        &store,
        PackageSyncOperation::Install { overwrite: false },
        &owner_a,
        &lock_a,
        &[admit_sample("wf-a", &[])],
        None,
    )
    .unwrap();
    assert!(
        replay_staged_sync_batch(
            &db_path,
            &binding,
            &prep_a.sync_tx_id,
            &prep_a.intent_digest
        )
        .unwrap()
    );

    let prep_b = preflight_claim_and_stage_batch(
        &store,
        PackageSyncOperation::Install { overwrite: false },
        &owner_b,
        &lock_b,
        &[admit_sample("wf-b", &[])],
        None,
    )
    .unwrap();
    assert!(
        replay_staged_sync_batch(
            &db_path,
            &binding,
            &prep_b.sync_tx_id,
            &prep_b.intent_digest
        )
        .unwrap()
    );

    // Project B cannot claim or overwrite Project A's workflow `wf-a`.
    let conflict = preflight_claim_and_stage_batch(
        &store,
        PackageSyncOperation::Update,
        &owner_b,
        &lock_b,
        &[admit_sample("wf-a", &[])],
        None,
    )
    .unwrap_err();
    assert!(matches!(
        conflict,
        WorkflowCatalogError::PackageWorkflowConflict { ref id, .. } if id == "wf-a"
    ));

    // User delete cannot delete package workflow.
    assert!(matches!(
        delete_user_workflow(&store, "wf-a"),
        Err(WorkflowCatalogError::OwnershipConflict { .. })
    ));

    // Visibility from Project B: sees user-wf, u-wf, wf-b; NEVER sees wf-a.
    let vis_b = CallerVisibility {
        project_store_root: Some("/projects/beta/.noko".into()),
        requested_scope: None,
    };
    assert!(
        lookup_visible_workflow(&store, "wf-a", &vis_b)
            .unwrap()
            .is_none()
    );
    assert!(
        lookup_visible_workflow(&store, "wf-b", &vis_b)
            .unwrap()
            .is_some()
    );
    assert!(
        lookup_visible_workflow(&store, "u-wf", &vis_b)
            .unwrap()
            .is_some()
    );
    assert!(
        lookup_visible_workflow(&store, "user-wf", &vis_b)
            .unwrap()
            .is_some()
    );

    // Removing `demo` in Project B deletes ONLY `wf-b` and leaves `wf-a` intact.
    let rem_b = preflight_claim_and_stage_batch(
        &store,
        PackageSyncOperation::Remove,
        &owner_b,
        &"4".repeat(64),
        &[],
        None,
    )
    .unwrap();
    assert_eq!(rem_b.batch.deletes, vec!["wf-b".to_owned()]);
    assert!(
        replay_staged_sync_batch(&db_path, &binding, &rem_b.sync_tx_id, &rem_b.intent_digest)
            .unwrap()
    );

    let vis_a = CallerVisibility {
        project_store_root: Some("/projects/alpha/.noko".into()),
        requested_scope: None,
    };
    assert!(
        lookup_visible_workflow(&store, "wf-a", &vis_a)
            .unwrap()
            .is_some()
    );
    assert!(
        lookup_visible_workflow(&store, "wf-b", &vis_b)
            .unwrap()
            .is_none()
    );
}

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
        let conn = Connection::open(&g14_path).unwrap();
        conn.pragma_update(None, "user_version", 14_u32).unwrap();
    }
    fs::set_permissions(&g14_path, fs::Permissions::from_mode(0o600)).unwrap();
    let before_bytes = fs::read(&g14_path).unwrap();
    let binding_g14 = RecoveryAuthorityBinding {
        target_db_path: canonical_db_path(&g14_path),
        target_db_authority_id: auth_a.clone(),
    };
    assert!(matches!(
        verify_recovery_authority_non_mutating(&g14_path, &binding_g14),
        Err(WorkflowCatalogError::DatabaseAuthorityMismatch(_))
    ));
    assert_eq!(fs::read(&g14_path).unwrap(), before_bytes);
    assert!(!dir_g14.path().join("db-g14.sqlite-wal").exists());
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

#[test]
fn reconcile_verified_store_sync_is_idempotent_and_prunes_orphans() {
    let (_dir, _path, store) = open_temp_db("reconcile.sqlite");
    let owner1 = PackageOwner {
        scope: PackageScope::User,
        store_root: "/home/u/.noko".into(),
        package_name: "p1".into(),
        package_version: Some("1.0.0".into()),
    };
    let owner2 = PackageOwner {
        scope: PackageScope::User,
        store_root: "/home/u/.noko".into(),
        package_name: "p2".into(),
        package_version: Some("1.0.0".into()),
    };
    let lock1 = "e".repeat(64);
    let wf1 = admit_sample("p1-wf", &[WorkflowAsset::dir("image")]);
    let wf2 = admit_sample("p2-wf", &[]);

    let sum1 = reconcile_verified_store_sync(
        &store,
        PackageScope::User,
        "/home/u/.noko",
        &lock1,
        &[(owner1.clone(), vec![wf1.clone()]), (owner2, vec![wf2])],
    )
    .unwrap();
    assert_eq!(sum1.inserted, 2);
    assert_eq!(sum1.updated, 0);
    assert_eq!(sum1.pruned, 0);

    // Re-running with identical state is a no-op with zero revision bumps.
    let sum2 = reconcile_verified_store_sync(
        &store,
        PackageScope::User,
        "/home/u/.noko",
        &lock1,
        &[(owner1.clone(), vec![wf1.clone()])],
    )
    .unwrap();
    assert_eq!(sum2.unchanged, 1);
    assert_eq!(sum2.pruned, 1);
    let row = lookup_visible_workflow(&store, "p1-wf", &CallerVisibility::default())
        .unwrap()
        .unwrap();
    assert_eq!(row.revision, 1);
    assert!(
        lookup_visible_workflow(&store, "p2-wf", &CallerVisibility::default())
            .unwrap()
            .is_none()
    );
    let state = read_package_sync_state(&store, PackageScope::User, "/home/u/.noko")
        .unwrap()
        .unwrap();
    assert_eq!(state.lock_digest, lock1);
}

#[test]
fn ephemeral_temp_tables_shadow_main_and_disappear_on_close() {
    let (_dir, db_path, store) = open_temp_db("ephemeral.sqlite");
    register_user_workflow(&store, &admit_sample("shared-wf", &[]), false).unwrap();
    register_user_workflow(&store, &admit_sample("main-only", &[]), false).unwrap();
    drop(store);

    {
        let db = open_db_file(&db_path).unwrap();
        let owner = PackageOwner {
            scope: PackageScope::Project,
            store_root: "/tmp/temp-run/.noko".into(),
            package_name: "temp-pkg".into(),
            package_version: Some("0.1.0".into()),
        };
        let eph_wf = admit_sample(
            "shared-wf",
            &[
                WorkflowAsset::dir("image"),
                WorkflowAsset::file("run.sh", b"echo temp".to_vec(), true),
            ],
        );
        populate_ephemeral_workflows(db.connection(), &owner, &[eph_wf]).unwrap();

        let (shadowed, from_eph) = lookup_with_ephemeral_overlay(
            db.connection(),
            "shared-wf",
            &CallerVisibility::default(),
        )
        .unwrap()
        .unwrap();
        assert!(from_eph);
        assert_eq!(shadowed.source_kind, WorkflowSourceKind::Package);
        let eph_assets =
            read_assets_with_ephemeral_overlay(db.connection(), "shared-wf", 1, true).unwrap();
        assert_eq!(eph_assets.len(), 2);

        let (fallback, from_eph_main) = lookup_with_ephemeral_overlay(
            db.connection(),
            "main-only",
            &CallerVisibility::default(),
        )
        .unwrap()
        .unwrap();
        assert!(!from_eph_main);
        assert_eq!(fallback.source_kind, WorkflowSourceKind::User);
    }

    // After closing connection, ephemeral rows are gone and main.workflows is untouched.
    let ro = open_db_file_strict_read_only(&db_path).unwrap();
    let (after, from_eph) =
        lookup_with_ephemeral_overlay(ro.connection(), "shared-wf", &CallerVisibility::default())
            .unwrap()
            .unwrap();
    assert!(!from_eph);
    assert_eq!(after.source_kind, WorkflowSourceKind::User);
}

#[test]
fn definition_history_bridge_validates_and_enforces_claims_and_ownership() {
    let (_dir, db_path, store) = open_temp_db("history-bridge.sqlite");
    let (catalog, actions) = default_ctx();
    let ctx = ValidationContext {
        catalog: &catalog,
        actions: &actions,
    };

    let v1_doc = json!({"id":"hist-wf","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"}]});
    let v2_doc = json!({"id":"hist-wf","description":"v2","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"}]});

    // Commit v1 and v2 atomically across workflows + definition_history.
    let (v1_id, rec1) = store
        .immediate_transaction(|tx| {
            definition_history::commit_with_catalog(tx, "hist-wf", None, &v1_doc, "{}", &[], &ctx)
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))
        })
        .unwrap();
    assert_eq!(rec1.revision, 1);

    let (v2_id, rec2) = store
        .immediate_transaction(|tx| {
            definition_history::commit_with_catalog(
                tx,
                "hist-wf",
                Some(v1_id),
                &v2_doc,
                "{}",
                &[],
                &ctx,
            )
            .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))
        })
        .unwrap();
    assert_eq!(rec2.revision, 2);

    // Undo and redo update workflows atomically.
    let undone = store
        .immediate_transaction(|tx| {
            definition_history::undo_with_catalog(tx, "hist-wf", v2_id, "{}", &[], &ctx)
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))
        })
        .unwrap()
        .unwrap();
    assert_eq!(undone.0, v1_id);
    assert_eq!(undone.1.revision, 3);

    // Invalid payload ("provider") is rejected atomically.
    let bad = store.immediate_transaction(|tx| {
        definition_history::commit_with_catalog(
            tx,
            "hist-wf",
            Some(v1_id),
            &v2_doc,
            r#"{"n":{"provider":"x"}}"#,
            &[],
            &ctx,
        )
        .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))
    });
    assert!(bad.is_err());

    // Claimed or package-owned workflow is rejected by both history bridge and raw history::commit.
    let owner = PackageOwner {
        scope: PackageScope::User,
        store_root: "/home/u/.noko".into(),
        package_name: "p".into(),
        package_version: Some("1.0.0".into()),
    };
    let prep = preflight_claim_and_stage_batch(
        &store,
        PackageSyncOperation::Install { overwrite: false },
        &owner,
        &"f".repeat(64),
        &[admit_sample("pkg-owned", &[])],
        None,
    )
    .unwrap();
    let claimed_err = store.immediate_transaction(|tx| {
        definition_history::commit(tx, "pkg-owned", &json!({"id":"pkg-owned"}))
    });
    assert!(claimed_err.is_err());

    let binding = RecoveryAuthorityBinding {
        target_db_path: canonical_db_path(&db_path),
        target_db_authority_id: read_catalog_authority(&store).unwrap(),
    };
    replay_staged_sync_batch(&db_path, &binding, &prep.sync_tx_id, &prep.intent_digest).unwrap();
    let pkg_err = store.immediate_transaction(|tx| {
        definition_history::commit(tx, "pkg-owned", &json!({"id":"pkg-owned"}))
    });
    assert!(pkg_err.is_err());
}

#[test]
fn pure_model_satisfies_all_seven_formal_contract_cases() {
    let digest_fn = |_: &str| "0".repeat(64);
    // 1. Malformed compact-looking text rejected.
    assert!(model::admit_workflow_pure("x", "{}", digest_fn).is_err());
    assert!(model::admit_workflow_pure("{bad}", "{}", digest_fn).is_err());
    assert!(!model::is_compact_json("x"));

    // 2 & 3. Pretty-printed JSON with inner spaces admitted & compacted; inner spaces preserved.
    let pretty = pretty_def_with_spaces("demo");
    assert!(!model::is_compact_json(&pretty));
    let (id, compact_def, compact_payloads, _) =
        model::admit_workflow_pure(&pretty, "{ }", digest_fn).unwrap();
    assert_eq!(id, "demo");
    assert!(model::is_compact_json(&compact_def));
    assert!(model::is_compact_json(&compact_payloads));
    assert!(compact_def.contains("hello   world"));

    // 4. Unknown node payload ID rejected.
    assert!(
        model::admit_workflow_pure(&valid_def("demo"), r#"{"missing":{}}"#, digest_fn).is_err()
    );

    // 5. Unsupported "provider" payload field rejected.
    assert!(
        model::admit_workflow_pure(&valid_def("demo"), r#"{"n":{"provider":"x"}}"#, digest_fn)
            .is_err()
    );

    // 6. Embedded-NUL workflow ID rejected.
    assert!(!model::valid_workflow_id("a\0b"));

    // 7. Two projects A and B with same package `demo`.
    let db = Vec::new();
    let db = model::sync_package_install(
        &db,
        PackageScope::Project,
        "/proj/a/.noko",
        "demo",
        &[(&valid_def("a"), "{}")],
        false,
        digest_fn,
    )
    .unwrap();
    let db = model::sync_package_install(
        &db,
        PackageScope::Project,
        "/proj/b/.noko",
        "demo",
        &[(&valid_def("b"), "{}")],
        false,
        digest_fn,
    )
    .unwrap();
    assert!(model::lookup_active_workflow(&db, "a", Some("/proj/b/.noko"), None).is_none());
    let db = model::sync_package_remove(&db, PackageScope::Project, "/proj/b/.noko", "demo");
    assert!(model::lookup_active_workflow(&db, "a", Some("/proj/a/.noko"), None).is_some());
    assert!(model::lookup_active_workflow(&db, "b", Some("/proj/b/.noko"), None).is_none());
}
