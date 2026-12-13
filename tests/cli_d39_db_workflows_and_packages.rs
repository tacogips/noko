#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;

use config_db::IsolatedNokoEnv;
use noko_sqlitex::turso::params;
use std::fs;

#[test]
fn d39_compact_json_persisted_and_pretty_shown() {
    let env = IsolatedNokoEnv::new();
    let source = env.root().join("source");
    fs::create_dir(&source).unwrap();
    let definition = serde_json::json!({
        "id": "fixture",
        "description": "spaces in strings stay intact",
        "nodes": [{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],
        "steps": [{"id":"run","nodeId":"run"}]
    });
    fs::write(
        source.join("workflow.json"),
        serde_json::to_string_pretty(&definition).unwrap(),
    )
    .unwrap();
    env.register_workflow_path(&source);
    let database =
        noko_store_sqlite::schema::open_db_file_strict_read_only(env.database_path()).unwrap();
    let stored: String = database
        .connection()
        .query_row(
            "SELECT definition_json FROM workflows WHERE id = ?1",
            params!["fixture"],
            |row| row.get(0),
        )
        .unwrap();
    let admitted: serde_json::Value = serde_json::from_str(&stored).unwrap();
    assert_eq!(stored, serde_json::to_string(&admitted).unwrap());
    for (key, value) in definition.as_object().unwrap() {
        assert_eq!(&admitted[key], value, "authored field {key}");
    }
    let pretty = env
        .command()
        .args(["workflow", "show", "fixture"])
        .output()
        .unwrap();
    assert!(
        pretty.status.success(),
        "{}",
        String::from_utf8_lossy(&pretty.stderr)
    );
    assert_eq!(
        String::from_utf8(pretty.stdout).unwrap().trim(),
        serde_json::to_string_pretty(&admitted).unwrap()
    );
    let compact = env
        .command()
        .args(["workflow", "show", "fixture", "--compact"])
        .output()
        .unwrap();
    assert!(
        compact.status.success(),
        "{}",
        String::from_utf8_lossy(&compact.stderr)
    );
    assert_eq!(String::from_utf8(compact.stdout).unwrap().trim(), stored);
}

#[test]
fn d39_default_validator_rejects_invalid_payload_atomically() {
    let env = IsolatedNokoEnv::new();
    let source = env.root().join("source");
    fs::create_dir_all(source.join("nodes")).unwrap();
    let definition = serde_json::json!({"id":"fixture", "nodes":[{"id":"run","nodeFile":"nodes/run.json"}], "steps":[{"id":"run","nodeId":"run"}]});
    fs::write(source.join("workflow.json"), definition.to_string()).unwrap();
    fs::write(
        source.join("nodes/run.json"),
        r#"{"id":"run","executionBackend":"codex-agent","model":"gpt"}"#,
    )
    .unwrap();
    env.register_workflow_path(&source);
    let snapshot = || {
        let db =
            noko_store_sqlite::schema::open_db_file_strict_read_only(env.database_path()).unwrap();
        let row: (String, String, i64) = db.connection().query_row("SELECT definition_json, payloads_json, revision FROM workflows WHERE id = 'fixture'", [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap();
        let history: i64 = db
            .connection()
            .query_row("SELECT COUNT(*) FROM definition_versions", [], |r| r.get(0))
            .unwrap();
        (row, history)
    };
    let before = snapshot();
    fs::write(
        source.join("nodes/run.json"),
        r#"{"id":"run","executionBackend":"codex-agent","model":"gpt","provider":"unsupported"}"#,
    )
    .unwrap();
    for args in [
        vec!["workflow", "update", "fixture", source.to_str().unwrap()],
        vec![
            "workflow",
            "register",
            "--overwrite",
            source.to_str().unwrap(),
        ],
    ] {
        let output = env.command().args(&args).output().unwrap();
        assert!(
            !output.status.success(),
            "invalid provider accepted by {args:?}"
        );
        assert_eq!(snapshot(), before);
    }
}

fn package_fixture(root: &std::path::Path, name: &str, workflow: &str) {
    let flow = root.join("flows").join(workflow);
    fs::create_dir_all(flow.join("nodes")).unwrap();
    fs::write(
        flow.join("workflow.json"),
        serde_json::json!({
            "workflowId":workflow, "entryStepId":"worker",
            "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
            "steps":[{"id":"worker", "nodeId":"worker"}]
        })
        .to_string(),
    )
    .unwrap();
    fs::write(
        flow.join("nodes/worker.json"),
        r#"{"id":"worker","executionBackend":"codex-agent","model":"gpt"}"#,
    )
    .unwrap();
    let manifest = |digest: &str| serde_json::json!({"name":name,"version":"1.0.0","workflowDirectory":"flows","registry":"default","workflows":[workflow],"dependencies":[],"integrity":{"algorithm":"sha256","format":noko_pkg::manifest::INTEGRITY_FORMAT,"digest":digest}});
    let path = root.join("noko-package.json");
    fs::write(
        &path,
        manifest(&format!("sha256:{}", "0".repeat(64))).to_string(),
    )
    .unwrap();
    let inspection = noko_pkg::integrity::inspect_package(root).unwrap();
    fs::write(path, manifest(inspection.digest()).to_string()).unwrap();
}

fn in_dir(env: &IsolatedNokoEnv, dir: &std::path::Path, args: &[&str]) -> std::process::Output {
    env.command().current_dir(dir).args(args).output().unwrap()
}

#[track_caller]
fn success(output: &std::process::Output) {
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn d39_package_scope_isolation_two_projects() {
    let env = IsolatedNokoEnv::new();
    let a = env.root().join("project-a");
    let b = env.root().join("project-b");
    for dir in [&a, &b] {
        fs::create_dir(dir).unwrap();
    }
    let src_a = env.root().join("source-a");
    let src_b = env.root().join("source-b");
    let src_user = env.root().join("source-user");
    package_fixture(&src_a, "demo", "wf-a");
    package_fixture(&src_b, "demo", "wf-b");
    package_fixture(&src_user, "shared", "wf-user");
    success(&in_dir(
        &env,
        &a,
        &["package", "install", src_a.to_str().unwrap()],
    ));
    success(&in_dir(
        &env,
        &b,
        &["package", "install", src_b.to_str().unwrap()],
    ));
    success(&in_dir(
        &env,
        &a,
        &[
            "package",
            "install",
            src_user.to_str().unwrap(),
            "--scope",
            "user",
        ],
    ));
    success(&in_dir(&env, &a, &["workflow", "show", "wf-a"]));
    success(&in_dir(&env, &b, &["workflow", "show", "wf-b"]));
    for dir in [&a, &b] {
        success(&in_dir(&env, dir, &["workflow", "show", "wf-user"]));
    }
    assert!(
        !in_dir(&env, &b, &["workflow", "show", "wf-a"])
            .status
            .success()
    );
    success(&in_dir(&env, &b, &["package", "remove", "demo"]));
    let db = noko_store_sqlite::schema::open_db_file_strict_read_only(env.database_path()).unwrap();
    for (id, count) in [("wf-a", 1), ("wf-b", 0), ("wf-user", 1)] {
        let actual: i64 = db
            .connection()
            .query_row(
                "SELECT COUNT(*) FROM workflows WHERE id = ?1",
                params![id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(actual, count, "{id}");
    }
    success(&in_dir(&env, &a, &["workflow", "show", "wf-a"]));
    assert!(
        !in_dir(&env, &b, &["workflow", "show", "wf-a"])
            .status
            .success()
    );
}

#[test]
fn d39_package_sync_idempotent_gen14_upgrade() {
    use noko_pkg::{
        materialize,
        package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig},
        skills::SkillScope,
    };
    let env = IsolatedNokoEnv::new();
    let project = env.root().join("project");
    let source = env.root().join("source");
    fs::create_dir(&project).unwrap();
    package_fixture(&source, "demo", "wf-sync");
    let item = materialize::source(&source, &project, None).unwrap();
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(project.join(".noko"), project.clone()),
        SkillScope::Project {
            working_directory: &project,
        },
    );
    store
        .install(
            &[InstallSource {
                materialized: &item,
                expected_digest: item.inspection().digest(),
                branch: None,
            }],
            OperationOptions::default(),
            |_| true,
        )
        .unwrap();
    let missing = in_dir(&env, &project, &["package", "run", "demo"]);
    assert!(!missing.status.success());
    assert!(String::from_utf8_lossy(&missing.stderr).contains("noko package sync"));
    success(&in_dir(&env, &project, &["package", "sync"]));
    let revision = || {
        let db =
            noko_store_sqlite::schema::open_db_file_strict_read_only(env.database_path()).unwrap();
        db.connection()
            .query_row(
                "SELECT revision FROM workflows WHERE id = 'wf-sync'",
                [],
                |r| r.get::<_, i64>(0),
            )
            .unwrap()
    };
    let before = revision();
    success(&in_dir(&env, &project, &["package", "sync"]));
    assert_eq!(revision(), before);
}

#[test]
fn d39_package_recovery_non_mutating_authority_gate() {
    use noko::composition::package_sync::SqlitePackageDbSyncHook;
    use noko_pkg::{
        DbSyncIntent, DbSyncPrepareContext, PackageDbSyncHook, materialize,
        package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig},
        skills::SkillScope,
        store_lock::StoreGuard,
    };
    use noko_store_sqlite::workflows::PackageScope;
    struct Interrupt(SqlitePackageDbSyncHook);
    impl PackageDbSyncHook for Interrupt {
        fn prepare_intent(
            &self,
            guard: &StoreGuard,
            ctx: &DbSyncPrepareContext,
        ) -> Result<Option<DbSyncIntent>, String> {
            self.0.prepare_intent(guard, ctx)
        }
        fn verify_recovery_authority(&self, intent: &DbSyncIntent) -> Result<(), String> {
            self.0.verify_recovery_authority(intent)
        }
        fn on_roll_forward(&self, _: &DbSyncIntent) -> Result<(), String> {
            Err("interrupted after journal".into())
        }
        fn on_roll_back(&self, intent: &DbSyncIntent) -> Result<(), String> {
            self.0.on_roll_back(intent)
        }
        fn on_clean_store_startup(&self, root: &std::path::Path) -> Result<(), String> {
            self.0.on_clean_store_startup(root)
        }
    }
    let env = IsolatedNokoEnv::new();
    let project = env.root().join("project");
    let source = env.root().join("source");
    fs::create_dir(&project).unwrap();
    package_fixture(&source, "demo", "wf-recovery");
    let item = materialize::source(&source, &project, None).unwrap();
    let hook = Interrupt(SqlitePackageDbSyncHook::new(
        env.database_path().to_path_buf(),
        PackageScope::Project,
        Default::default(),
    ));
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(project.join(".noko"), project.clone()),
        SkillScope::Project {
            working_directory: &project,
        },
    )
    .with_db_sync_hook(&hook);
    assert!(
        store
            .install(
                &[InstallSource {
                    materialized: &item,
                    expected_digest: item.inspection().digest(),
                    branch: None
                }],
                OperationOptions::default(),
                |_| true
            )
            .is_err()
    );
    let journal = project.join(".noko/packages/.pkg-txn.json");
    assert!(fs::read_to_string(&journal).unwrap().contains("SyncingDb"));
    drop(store);
    let db_a = env.database_path();
    let db_b = db_a.with_file_name("backup.sqlite");
    let checkpoint = noko_store_sqlite::schema::open_db_file(db_a).unwrap();
    checkpoint
        .connection()
        .execute_batch("PRAGMA wal_checkpoint(TRUNCATE)")
        .unwrap();
    drop(checkpoint);
    let original = fs::read(db_a).unwrap();
    let base = env.default_config_toml();
    let alternate = base.replace(db_a.to_str().unwrap(), db_b.to_str().unwrap());
    env.set_config(&alternate);
    let missing = in_dir(&env, &project, &["package", "sync"]);
    assert!(!missing.status.success());
    assert!(
        String::from_utf8_lossy(&missing.stderr).contains("authority mismatch"),
        "stderr: {}; alternate database exists: {}",
        String::from_utf8_lossy(&missing.stderr),
        db_b.exists()
    );
    assert!(!db_b.exists());
    fs::write(&db_b, &original).unwrap();
    let backup = in_dir(&env, &project, &["package", "sync"]);
    assert!(!backup.status.success());
    assert!(
        String::from_utf8_lossy(&backup.stderr).contains("authority mismatch"),
        "stderr: {}",
        String::from_utf8_lossy(&backup.stderr)
    );
    assert_eq!(fs::read(&db_b).unwrap(), original);
    env.set_config(&base);
    let legacy = noko_store_sqlite::schema::open_db_file(db_a).unwrap();
    legacy
        .connection()
        .execute_batch("PRAGMA user_version=14; PRAGMA wal_checkpoint(TRUNCATE)")
        .unwrap();
    drop(legacy);
    let before = fs::read(db_a).unwrap();
    // Turso leaves its (truncated) sidecars after close; the refused sync must
    // neither create nor change any of them.
    let sidecar = |suffix: &str| fs::read(format!("{}{suffix}", db_a.display())).ok();
    let sidecars_before: Vec<_> = ["-wal", "-shm", "-tshm"].map(sidecar).into();
    let failed = in_dir(&env, &project, &["package", "sync"]);
    assert!(!failed.status.success());
    assert_eq!(fs::read(db_a).unwrap(), before);
    let sidecars_after: Vec<_> = ["-wal", "-shm", "-tshm"].map(sidecar).into();
    assert_eq!(sidecars_after, sidecars_before);
    fs::write(db_a, original).unwrap();
    success(&in_dir(&env, &project, &["package", "sync"]));
    assert!(!journal.exists());
}

#[path = "bundle_command_support/mod.rs"]
mod bundle_command_support;

#[test]
fn d39_bundle_runs_after_import_dir_deleted() {
    use bundle_command_support::{Engine, Host, script, write};
    let env = IsolatedNokoEnv::new();
    let host = Host::new(Engine::Fake);
    let source = host.root.join("bundle");
    write(
        &source.join("workflow.json"),
        &serde_json::json!({"id":"flow", "nodes":[{"id":"work","nodeFile":"nodes/work.json"},{"id":"context","nodeFile":"nodes/context.json"}], "steps":[{"id":"work","nodeId":"work","transitions":[{"toStepId":"context"}]},{"id":"context","nodeId":"context"}]}),
    );
    write(
        &source.join("nodes/work.json"),
        &serde_json::json!({"id":"work","nodeType":"command","variables":{},"sandbox":host.sandbox(),"command":{"scriptPath":"scripts/run.sh","workingDirectory":"scripts"}}),
    );
    let mut context_node = host.image_node("context");
    context_node["container"]["build"] =
        serde_json::json!({"contextPath":"image","containerfilePath":"Containerfile"});
    write(&source.join("nodes/context.json"), &context_node);
    fs::write(source.join("Containerfile"), "FROM scratch\n").unwrap();
    script(
        &source.join("scripts/run.sh"),
        "#!/bin/sh\nIFS= read -r envelope\nprintf '{\"marker\":\"db-bundle-executed\"}\\n'\n",
    );
    fs::create_dir(source.join("image")).unwrap();
    let command = |args: &[&str]| {
        let isolated = env.command();
        let mut cmd = host.command();
        for (key, value) in isolated.get_envs() {
            if let Some(value) = value {
                cmd.env(key, value);
            } else {
                cmd.env_remove(key);
            }
        }
        cmd.args(args).output().unwrap()
    };
    success(&command(&[
        "workflow",
        "register",
        source.to_str().unwrap(),
    ]));
    fs::remove_dir_all(&source).unwrap();
    // Note: noko-sandbox intentionally forbids empty container workingDirectory (verified by
    // crates/services/noko-sandbox/src/container_run/desktop/tests.rs); verify the bundle
    // directory asset (`scripts`) is persisted in workflow_assets and executes after source deletion.
    let assert_scripts_dir_asset = || {
        let db =
            noko_store_sqlite::schema::open_db_file_strict_read_only(env.database_path()).unwrap();
        let count: i64 = db.connection().query_row(
            "SELECT count(*) FROM workflow_assets WHERE workflow_id = 'flow' AND relative_path = 'scripts' AND asset_kind = 'dir'",
            [], |row| row.get(0),
        ).unwrap();
        assert_eq!(count, 1);
    };
    assert_scripts_dir_asset();
    let db = noko_store_sqlite::schema::open_db_file_strict_read_only(env.database_path()).unwrap();
    let count: i64 = db.connection().query_row(
        "SELECT count(*) FROM workflow_assets WHERE workflow_id = 'flow' AND ((relative_path = 'image' AND asset_kind = 'dir') OR (relative_path = 'Containerfile' AND asset_kind = 'file'))",
        [], |row| row.get(0),
    ).unwrap();
    assert_eq!(count, 2);
    drop(db);
    success(&command(&["run", "flow"]));
    assert_scripts_dir_asset();
    let db = noko_store_sqlite::schema::open_db_file_strict_read_only(env.database_path()).unwrap();
    let mut stmt = db
        .connection()
        .prepare("SELECT payload FROM workflow_runtime_payloads")
        .unwrap();
    let payloads: Vec<Vec<u8>> = stmt
        .query_map([], |r| r.get(0))
        .unwrap()
        .map(Result::unwrap)
        .collect();
    assert!(
        payloads
            .iter()
            .any(|p| String::from_utf8_lossy(p).contains("db-bundle-executed"))
    );
    assert!(
        payloads
            .iter()
            .any(|p| String::from_utf8_lossy(p).contains("\"context\""))
    );
    assert!(
        host.calls()
            .iter()
            .any(|call| call.contains("image inspect") && call.contains("noko-build:"))
    );
}

#[test]
fn d39_package_temp_run_uses_ephemeral_sqlite_zero_pollution() {
    use bundle_command_support::{Engine, Host, bundle, write};
    let env = IsolatedNokoEnv::new();
    let host = Host::new(Engine::Fake);
    let source = host.root.join("package");
    bundle(&host, &source.join("flows/demo"), "demo");
    let manifest_path = source.join("noko-package.json");
    let update_manifest = |workflows: &[&str]| {
        let manifest = |digest: &str| serde_json::json!({"name":"demo","version":"1.0.0","workflowDirectory":"flows","workflows":workflows,"integrity":{"algorithm":"sha256","format":noko_pkg::manifest::INTEGRITY_FORMAT,"digest":digest}});
        write(
            &manifest_path,
            &manifest(&format!("sha256:{}", "0".repeat(64))),
        );
        let digest = noko_pkg::integrity::inspect_package(&source)
            .unwrap()
            .digest()
            .to_owned();
        write(&manifest_path, &manifest(&digest));
    };
    update_manifest(&["demo"]);
    let command = |args: &[&str]| {
        let isolated = env.command();
        let mut cmd = host.command();
        for (key, value) in isolated.get_envs() {
            if let Some(value) = value {
                cmd.env(key, value);
            } else {
                cmd.env_remove(key);
            }
        }
        cmd.args(args).output().unwrap()
    };
    for sub in ["temp-run", "run"] {
        success(&command(&[
            "package",
            sub,
            source.to_str().unwrap(),
            "--variables",
            r#"{"name":"Ada"}"#,
        ]));
        let db =
            noko_store_sqlite::schema::open_db_file_strict_read_only(env.database_path()).unwrap();
        let count: i64 = db
            .connection()
            .query_row("SELECT COUNT(*) FROM main.workflows", [], |r| r.get(0))
            .unwrap();
        assert_eq!(count, 0);
    }
    let bad = source.join("flows/bad");
    write(
        &bad.join("workflow.json"),
        &serde_json::json!({"id":"bad","nodes":[{"id":"broken","nodeFile":"node.json"}],"steps":[{"id":"broken","nodeId":"broken"}]}),
    );
    write(
        &bad.join("node.json"),
        &serde_json::json!({"id":"broken","executionBackend":"codex-agent","model":"gpt","provider":"unsupported"}),
    );
    update_manifest(&["demo", "bad"]);
    let result = command(&["package", "temp-run", source.to_str().unwrap()]);
    assert_eq!(
        result.status.code(),
        Some(1),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let db = noko_store_sqlite::schema::open_db_file_strict_read_only(env.database_path()).unwrap();
    let count: i64 = db
        .connection()
        .query_row("SELECT COUNT(*) FROM main.workflows", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 0);
}

#[test]
fn d39_export_round_trips_blocked_payload_directories() {
    use bundle_command_support::{script, write};
    use std::os::unix::fs::PermissionsExt;
    let env = IsolatedNokoEnv::new();
    for (id, double_blocked) in [("collision", false), ("blocked", true)] {
        let source = env.root().join(format!("source-{id}"));
        let export = env.root().join(format!("export-{id}"));
        write(
            &source.join("workflow.json"),
            &serde_json::json!({"id":id,"nodes":[
                {"id":"worker","nodeFile":"worker.json","stallRecovery":{"enabled":true,"stallThresholdSeconds":60}},
                {"id":"asset","kind":"command","sandbox":{"backend":"container","container":{"runtime":"docker","image":"fixture:local"}},"command":{"executable":if double_blocked { "nodes" } else { "nodes/worker.json" },"workingDirectory":"image"}},
                {"id":"blocker","kind":"command","sandbox":{"backend":"container","container":{"runtime":"docker","image":"fixture:local"}},"command":{"scriptPath":if double_blocked { ".noko-exported-payloads" } else { "app..data/input.txt" }}},
                {"id":"reader","kind":"command","sandbox":{"backend":"container","container":{"runtime":"docker","image":"fixture:local"}},"command":{"scriptPath":"app..data/input.txt"}}
            ],"steps":[
                {"id":"worker","nodeId":"worker","transitions":[{"toStepId":"asset"}]},
                {"id":"asset","nodeId":"asset","transitions":[{"toStepId":"blocker"}]},
                {"id":"blocker","nodeId":"blocker","transitions":[{"toStepId":"reader"}]},
                {"id":"reader","nodeId":"reader"}
            ]}),
        );
        write(
            &source.join("worker.json"),
            &serde_json::json!({"id":"worker","executionBackend":"codex-agent","model":"gpt","requiredEnvironment":["TOKEN"]}),
        );
        if double_blocked {
            script(&source.join("nodes"), "#!/bin/sh\necho nodes\n");
            fs::write(source.join(".noko-exported-payloads"), b"blocker").unwrap();
        } else {
            fs::create_dir(source.join("nodes")).unwrap();
            fs::write(source.join("nodes/worker.json"), b"asset").unwrap();
        }
        fs::create_dir(source.join("image")).unwrap();
        fs::create_dir(source.join("app..data")).unwrap();
        fs::write(source.join("app..data/input.txt"), b"input").unwrap();
        for path in [
            if double_blocked {
                "nodes"
            } else {
                "nodes/worker.json"
            },
            if double_blocked {
                ".noko-exported-payloads"
            } else {
                "app..data/input.txt"
            },
            "app..data/input.txt",
        ] {
            fs::set_permissions(source.join(path), fs::Permissions::from_mode(0o700)).unwrap();
        }
        env.register_workflow_path(&source);
        let snapshot = || {
            let db = noko_store_sqlite::schema::open_db_file_strict_read_only(env.database_path())
                .unwrap();
            let row: (String, String) = db
                .connection()
                .query_row(
                    "SELECT definition_json,payloads_json FROM workflows WHERE id=?1",
                    params![id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            let mut stmt = db.connection().prepare("SELECT relative_path,asset_kind,is_executable,content FROM workflow_assets WHERE workflow_id=?1 AND revision=(SELECT revision FROM workflows WHERE id=?1) ORDER BY relative_path").unwrap();
            let assets: Vec<(String, String, i64, Option<Vec<u8>>)> = stmt
                .query_map(params![id], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
                })
                .unwrap()
                .map(Result::unwrap)
                .collect();
            (row, assets)
        };
        let before = snapshot();
        assert!(
            !env.command()
                .args(["workflow", "export", id])
                .output()
                .unwrap()
                .status
                .success()
        );
        success(
            &env.command()
                .args(["workflow", "export", id, "--dir", export.to_str().unwrap()])
                .output()
                .unwrap(),
        );
        if double_blocked {
            assert_eq!(
                fs::read(export.join("nodes")).unwrap(),
                b"#!/bin/sh\necho nodes\n"
            );
            assert_eq!(
                fs::read(export.join(".noko-exported-payloads")).unwrap(),
                b"blocker"
            );
            assert!(
                export
                    .join(".noko-exported-payloads-1/worker.json")
                    .is_file()
            );
        } else {
            assert_eq!(
                fs::read(export.join("nodes/worker.json")).unwrap(),
                b"asset"
            );
            assert!(export.join(".noko-exported-payloads/worker.json").is_file());
        }
        assert!(export.join("image").is_dir());
        assert_eq!(
            fs::read(export.join("app..data/input.txt")).unwrap(),
            b"input"
        );
        env.register_workflow_path(&export);
        let after = snapshot();
        assert_eq!(before.0.1, after.0.1);
        assert_eq!(before.1, after.1);
        let normalize = |text: &str| {
            let mut definition: serde_json::Value = serde_json::from_str(text).unwrap();
            for field in ["nodes", "nodeRegistry"] {
                if let Some(nodes) = definition
                    .get_mut(field)
                    .and_then(serde_json::Value::as_array_mut)
                {
                    for node in nodes {
                        if let Some(object) = node.as_object_mut() {
                            object.remove("nodeFile");
                            object.remove("requiredEnvironment");
                        }
                    }
                }
            }
            definition
        };
        assert_eq!(normalize(&before.0.0), normalize(&after.0.0));
        let definition: serde_json::Value = serde_json::from_str(&after.0.0).unwrap();
        assert_eq!(definition["nodes"][0]["stallRecovery"]["enabled"], true);
        let payloads: serde_json::Value = serde_json::from_str(&after.0.1).unwrap();
        assert_eq!(
            payloads["worker"]["requiredEnvironment"],
            serde_json::json!(["TOKEN"])
        );
    }
}
