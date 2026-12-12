//! Unit tests for package DB sync, `noko package sync`, and ephemeral temp runs (D39 §5.2–§5.4).
#![forbid(unsafe_code)]

use super::*;
use crate::commands::work::package::parse;
use noko_pkg::{
    integrity::inspect_package,
    materialize,
    package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig},
    skills::SkillScope,
};
use noko_store_sqlite::workflows::{
    WorkflowListFilter, WorkflowSourceKind, admit_workflow, list_visible_workflows,
    lookup_visible_workflow, register_user_workflow,
};
use tokio_util::sync::CancellationToken;

fn test_ctx(root: &Path, cwd: &Path) -> Composition {
    let xdg = root.join("xdg");
    let cfg_dir = xdg.join("noko");
    noko_fsafe::ensure_private_dir(&cfg_dir, &Default::default()).unwrap();
    let db = root.join("data/noko.sqlite");
    let artifacts = root.join("data/artifacts");
    let events = root.join("data/events");
    let web_auth = root.join("data/web-auth");
    let cfg_text = format!(
        "[paths]\ndatabase = \"{}\"\nartifact_root = \"{}\"\nevent_root = \"{}\"\nweb_auth_root = \"{}\"\n",
        db.display(),
        artifacts.display(),
        events.display(),
        web_auth.display()
    );
    noko_fsafe::write_private(&cfg_dir.join("config.toml"), cfg_text.as_bytes()).unwrap();
    let mut env = noko_sandbox::EnvMap::default();
    env.insert("XDG_CONFIG_HOME".into(), xdg.display().to_string());
    env.insert("HOME".into(), root.join("home").display().to_string());
    std::fs::create_dir_all(root.join("home")).unwrap();
    Composition::from_parts(
        Default::default(),
        env,
        root.join("home"),
        cwd.to_path_buf(),
        root.join("home/.noko/nokoapp"),
        root.join("bin/noko"),
    )
}

fn write_workflow_package(
    dir: &Path,
    pkg_name: &str,
    version: &str,
    workflows: &[(&str, serde_json::Value)],
) {
    std::fs::create_dir_all(dir).unwrap();
    if workflows.len() == 1 {
        std::fs::write(
            dir.join("workflow.json"),
            serde_json::to_vec_pretty(&workflows[0].1).unwrap(),
        )
        .unwrap();
    } else {
        let wf_root = dir.join("workflows");
        std::fs::create_dir_all(&wf_root).unwrap();
        for (sub, val) in workflows {
            let sub_dir = wf_root.join(sub);
            std::fs::create_dir_all(&sub_dir).unwrap();
            std::fs::write(
                sub_dir.join("workflow.json"),
                serde_json::to_vec_pretty(val).unwrap(),
            )
            .unwrap();
        }
    }
    let mut manifest = if workflows.len() == 1 {
        serde_json::json!({
            "name": pkg_name,
            "version": version,
            "workflowDirectory": ".",
            "integrity": {
                "algorithm": "sha256",
                "format": "noko-pkg-sha256-v1",
                "digest": format!("sha256:{}", "0".repeat(64))
            }
        })
    } else {
        let paths: Vec<String> = workflows
            .iter()
            .map(|(sub, _)| format!("workflows/{sub}"))
            .collect();
        serde_json::json!({
            "name": pkg_name,
            "version": version,
            "workflows": paths,
            "integrity": {
                "algorithm": "sha256",
                "format": "noko-pkg-sha256-v1",
                "digest": format!("sha256:{}", "0".repeat(64))
            }
        })
    };
    std::fs::write(
        dir.join("noko-package.json"),
        serde_json::to_vec_pretty(&manifest).unwrap(),
    )
    .unwrap();
    let inspected = inspect_package(dir).unwrap();
    manifest["integrity"]["digest"] = inspected.digest().into();
    std::fs::write(
        dir.join("noko-package.json"),
        serde_json::to_vec_pretty(&manifest).unwrap(),
    )
    .unwrap();
}

fn simple_workflow(id: &str) -> serde_json::Value {
    serde_json::json!({
        "id": id,
        "nodes": [{"id": "n1", "kind": "agent"}],
        "steps": [{"id": "s1", "nodeId": "n1"}]
    })
}

#[test]
fn removed_flags_rejected_with_usage_error() {
    for op in [
        "init", "run", "temp-run", "install", "update", "ci", "checkout", "remove", "status",
        "list",
    ] {
        for flag in ["--workflow-definition-dir", "--from-registry"] {
            let argv = vec![op.to_owned(), flag.to_owned(), "x".to_owned()];
            assert!(
                parse(&argv, "package").is_err(),
                "expected {op} {flag} to fail with UsageError"
            );
        }
    }
}

#[tokio::test]
async fn install_update_remove_sync_db_and_reject_user_conflict() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let ctx = test_ctx(&root, &project);

    let src_dir = root.join("pkg-alpha");
    write_workflow_package(
        &src_dir,
        "alpha",
        "1.0.0",
        &[("wf", simple_workflow("alpha-wf"))],
    );

    // Install via CLI invocation (wired with SqlitePackageDbSyncHook).
    let inv = parse(
        &["install".into(), src_dir.display().to_string()],
        "package",
    )
    .unwrap();
    let status = inv.execute(&ctx, CancellationToken::new()).await;
    assert_eq!(status, ExitStatus::Success);

    // Verify workflow row exists in SQLite with exact scoped PackageOwner.
    let store = LocalSessionStore::open_configured(&ctx).unwrap();
    let vis = CallerVisibility {
        project_store_root: Some(project.join(".noko").to_string_lossy().into_owned()),
        requested_scope: Some(DbPackageScope::Project),
    };
    let rec = lookup_visible_workflow(&store.store, "alpha-wf", &vis)
        .unwrap()
        .expect("installed workflow must be synced to SQLite");
    assert_eq!(rec.source_kind, WorkflowSourceKind::Package);
    assert_eq!(rec.source_package.as_deref(), Some("alpha"));
    assert_eq!(rec.source_package_version.as_deref(), Some("1.0.0"));

    // Update package to v2.0.0 with renamed workflow -> old workflow pruned, new upserted.
    write_workflow_package(
        &src_dir,
        "alpha",
        "2.0.0",
        &[("wf", simple_workflow("alpha-wf-v2"))],
    );
    let inv = parse(&["update".into(), "alpha".into()], "package").unwrap();
    assert_eq!(
        inv.execute(&ctx, CancellationToken::new()).await,
        ExitStatus::Success
    );
    assert!(
        lookup_visible_workflow(&store.store, "alpha-wf", &vis)
            .unwrap()
            .is_none()
    );
    let rec2 = lookup_visible_workflow(&store.store, "alpha-wf-v2", &vis)
        .unwrap()
        .expect("updated workflow must be in SQLite");
    assert_eq!(rec2.source_package_version.as_deref(), Some("2.0.0"));

    // Remove package -> workflow removed from SQLite.
    let inv = parse(&["remove".into(), "alpha".into()], "package").unwrap();
    assert_eq!(
        inv.execute(&ctx, CancellationToken::new()).await,
        ExitStatus::Success
    );
    assert!(
        lookup_visible_workflow(&store.store, "alpha-wf-v2", &vis)
            .unwrap()
            .is_none()
    );

    // Seed a user-owned workflow 'conflict-wf', then attempt to install a package with same ID -> fails closed!
    let catalog = default_plugin_catalog();
    let vctx = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let user_wf = admit_workflow(
        &simple_workflow("conflict-wf").to_string(),
        "{}",
        &[],
        &vctx,
    )
    .unwrap();
    register_user_workflow(&store.store, &user_wf, false).unwrap();

    let conflict_dir = root.join("pkg-conflict");
    write_workflow_package(
        &conflict_dir,
        "conflict-pkg",
        "1.0.0",
        &[("wf", simple_workflow("conflict-wf"))],
    );
    let inv = parse(
        &["install".into(), conflict_dir.display().to_string()],
        "package",
    )
    .unwrap();
    assert_eq!(
        inv.execute(&ctx, CancellationToken::new()).await,
        ExitStatus::Failure
    );
    // User-owned row must remain untouched.
    let still_user =
        lookup_visible_workflow(&store.store, "conflict-wf", &CallerVisibility::default())
            .unwrap()
            .unwrap();
    assert_eq!(still_user.source_kind, WorkflowSourceKind::User);
}

#[tokio::test]
async fn package_sync_reconciles_idempotently_and_fails_closed_on_unsynced_or_corrupt() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let ctx = test_ctx(&root, &project);

    // Simulate pre-existing gen-14 package installed WITHOUT DB sync hook.
    let src_dir = root.join("pkg-legacy");
    write_workflow_package(
        &src_dir,
        "legacy",
        "1.0.0",
        &[("wf", simple_workflow("legacy-wf"))],
    );
    let materialized = materialize::source(&src_dir, &project, None).unwrap();
    let pkg_store = PackageStore::new(
        StoreConfig::with_lockfile_root(project.join(".noko"), project.clone()),
        SkillScope::Project {
            working_directory: &project,
        },
    );
    pkg_store
        .install(
            &[InstallSource {
                materialized: &materialized,
                expected_digest: materialized.inspection().digest(),
                branch: None,
            }],
            OperationOptions::default(),
            |_| false,
        )
        .unwrap();

    // Running `package run legacy` before sync must fail closed with UNSYNCED_HINT.
    let inv = parse(&["run".into(), "legacy".into()], "package").unwrap();
    assert_eq!(
        inv.execute(&ctx, CancellationToken::new()).await,
        ExitStatus::Failure
    );

    // First `package sync` reconciles into empty gen-15 DB.
    let status = run_sync(&ctx, SyncScope::Project, true).unwrap();
    assert_eq!(status, ExitStatus::Success);

    let store = LocalSessionStore::open_configured(&ctx).unwrap();
    let vis = CallerVisibility {
        project_store_root: Some(project.join(".noko").to_string_lossy().into_owned()),
        requested_scope: Some(DbPackageScope::Project),
    };
    let rec1 = lookup_visible_workflow(&store.store, "legacy-wf", &vis)
        .unwrap()
        .expect("synced workflow must exist");
    assert_eq!(rec1.revision, 1);

    // Second `package sync` is a clean exit-0 no-op with zero revision bump.
    let status = run_sync(&ctx, SyncScope::Project, true).unwrap();
    assert_eq!(status, ExitStatus::Success);
    let rec2 = lookup_visible_workflow(&store.store, "legacy-wf", &vis)
        .unwrap()
        .unwrap();
    assert_eq!(rec2.revision, 1);

    // Pending journal -> fails closed atomically.
    let journal = project.join(".noko/packages/.pkg-txn.json");
    std::fs::write(&journal, b"{}").unwrap();
    assert_eq!(
        run_sync(&ctx, SyncScope::Project, true).unwrap(),
        ExitStatus::Failure
    );
    std::fs::remove_file(&journal).unwrap();

    // Tamper with installed package file -> digest mismatch fails closed atomically.
    let installed_wf = project.join(".noko/packages/legacy/workflow.json");
    std::fs::write(&installed_wf, b"{\"tampered\":true}").unwrap();
    assert_eq!(
        run_sync(&ctx, SyncScope::Project, true).unwrap(),
        ExitStatus::Failure
    );
}

#[tokio::test]
async fn temp_run_uses_ephemeral_tables_and_rejects_invalid_secondary_workflow() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let ctx = test_ctx(&root, &project);

    // 1. Valid package executed with mock scenario leaves ZERO rows in main.workflows.
    let valid_pkg = root.join("temp-valid");
    write_workflow_package(
        &valid_pkg,
        "temp-valid",
        "1.0.0",
        &[("wf", simple_workflow("temp-wf"))],
    );
    let scenario_path = root.join("scenario.json");
    std::fs::write(
        &scenario_path,
        serde_json::to_vec(&serde_json::json!({
            "mode": "strict",
            "nodes": {
                "n1": [{"output": {"ok": true}}]
            }
        }))
        .unwrap(),
    )
    .unwrap();

    let inv = parse(
        &[
            "temp-run".into(),
            valid_pkg.display().to_string(),
            "--mock-scenario".into(),
            scenario_path.display().to_string(),
            "--output".into(),
            "json".into(),
        ],
        "package",
    )
    .unwrap();
    assert_eq!(
        inv.execute(&ctx, CancellationToken::new()).await,
        ExitStatus::Success
    );

    let store = LocalSessionStore::open_configured(&ctx).unwrap();
    let rows = list_visible_workflows(&store.store, &WorkflowListFilter::default()).unwrap();
    assert!(
        rows.is_empty(),
        "temp-run must leave zero rows in main.workflows"
    );

    // 2. Package with a valid primary workflow and an INVALID secondary workflow aborts with exit 1!
    let bad_pkg = root.join("temp-bad-secondary");
    let invalid_wf = serde_json::json!({
        "id": "bad-secondary",
        "nodes": [{"id": "n1", "kind": "agent"}],
        "steps": [{"id": "s1", "nodeId": "missing-node"}]
    });
    write_workflow_package(
        &bad_pkg,
        "temp-bad",
        "1.0.0",
        &[
            ("good", simple_workflow("good-primary")),
            ("bad", invalid_wf),
        ],
    );
    let inv = parse(
        &[
            "temp-run".into(),
            bad_pkg.display().to_string(),
            "--mock-scenario".into(),
            scenario_path.display().to_string(),
        ],
        "package",
    )
    .unwrap();
    assert_eq!(
        inv.execute(&ctx, CancellationToken::new()).await,
        ExitStatus::Failure
    );
}
