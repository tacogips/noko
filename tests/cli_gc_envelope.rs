//! Riela-compatible `gc --output json` targets and Riela store admission.
#![forbid(unsafe_code)]

mod cli_gc_support;
mod common;

use chrono::{TimeZone, Utc};
use noko_session::{SessionId, SessionSnapshot, SessionStatus};
use noko_store_sqlite::SqliteStore;
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    process::Output,
};

fn report(output: &Output) -> Value {
    serde_json::from_slice(&output.stdout).unwrap_or_else(|error| {
        panic!("{error}: {}", String::from_utf8_lossy(&output.stderr));
    })
}

fn ok(output: &Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    report(output)
}

fn set_mode(path: &Path, mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
}

fn private_dir(path: &Path) {
    std::fs::create_dir_all(path).unwrap();
    set_mode(path, 0o700);
}

fn store(dir: &Path, sessions: &[(&str, SessionStatus)]) {
    private_dir(dir);
    let database = noko_store_sqlite::schema::open(dir).unwrap();
    let store = SqliteStore::from_database(database);
    let time = Utc.timestamp_opt(1, 0).unwrap();
    for (id, status) in sessions {
        let snapshot = SessionSnapshot {
            session_id: SessionId::new(*id).unwrap(),
            root_session_id: SessionId::new(*id).unwrap(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("fixture").unwrap(),
            status: *status,
            failure_kind: None,
            current_step_id: None,
            created_at: time,
            updated_at: time,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        store
            .create_owned_snapshot(&snapshot, noko_workflow::LOCAL_OWNER, "fixture")
            .unwrap();
    }
}

fn sessions(dir: &Path) -> i64 {
    let db = noko_sqlitex::turso::Database::open(
        &dir.join("runtime-message-log.sqlite"),
        noko_sqlitex::turso::OpenMode::StrictReadOnly,
        &noko_sqlitex::turso::SqliteOptions::read_only_default(),
        tokio_util::sync::CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .query_row("SELECT count(*) FROM workflow_runtime_snapshots", (), |r| {
            r.get(0)
        })
        .unwrap()
}

fn target<'a>(report: &'a Value, kind: &str) -> &'a Value {
    report["targets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|target| target["kind"] == kind)
        .unwrap_or_else(|| panic!("no {kind} target: {report}"))
}

/// Every object key that Riela emits must also be present in Noko's report.
fn assert_has_keys(riela: &Value, noko: &Value, path: &str) {
    let Some(object) = riela.as_object() else {
        return;
    };
    for (key, value) in object {
        // `definitions` is not collected by Noko gc.
        if key == "definitions" {
            continue;
        }
        let found = noko
            .get(key)
            .unwrap_or_else(|| panic!("missing {path}/{key}: {noko}"));
        assert_has_keys(value, found, &format!("{path}/{key}"));
    }
}

#[test]
fn shared_riela_fixture_runs_and_gc_emits_riela_targets() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let fixture = root.join("testdata/parity/fixtures/retention/riela");
    let scenario = fixture.join("synthetic-worker/mock-scenario.json");
    env.register_workflow_path(&fixture.join("synthetic-worker"));
    let run = ok(&env
        .command()
        .args([
            "workflow",
            "run",
            "synthetic-worker",
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--output",
            "json",
        ])
        .output()
        .unwrap());
    assert_eq!(run["status"], "completed", "{run}");
    let recorded: Value = serde_json::from_slice(
        &std::fs::read(
            root.join("testdata/parity/expected/feat-surface-gc-sweep-e4a1afec.riela.json"),
        )
        .unwrap(),
    )
    .unwrap();
    let args = [
        "gc",
        "--scope",
        "user",
        "--results-max-age-days",
        "1",
        "--results-max-total-bytes",
        "1",
        "--output",
        "json",
    ];
    let mut preview_args = args.to_vec();
    preview_args.push("--dry-run");
    for (step, args, dry) in [(2, preview_args.as_slice(), true), (4, &args[..], false)] {
        let value = ok(&env.command().args(args).output().unwrap());
        let riela = &recorded["evidence"]["steps"][step]["events"][0];
        assert_eq!(value["dryRun"], dry);
        assert_eq!(value["dry_run"], dry);
        assert_eq!(value["trigger"], riela["trigger"]);
        assert_eq!(value["removed"], json!([]));
        let explicit = target(&value, "user");
        let expected = riela["targets"]
            .as_array()
            .unwrap()
            .iter()
            .find(|target| target["kind"] == "explicit")
            .unwrap();
        assert_has_keys(expected, explicit, "explicit");
        assert_eq!(explicit["status"], "completed");
        for key in [
            "state",
            "policySource",
            "policy",
            "selectedCount",
            "removedCount",
            "capAchieved",
            "protected",
            "protectedFamilies",
            "pendingCleanupCount",
            "workLimitReached",
            "orphanSessionCount",
        ] {
            assert_eq!(
                explicit["results"][key], expected["results"][key],
                "results/{key}"
            );
        }
        for category in ["messages", "logs"] {
            for key in ["state", "policySource", "policy", "selectedCount"] {
                assert_eq!(
                    explicit[category].get(key),
                    expected[category].get(key),
                    "{category}/{key}"
                );
            }
        }
        assert_eq!(
            explicit["messages"]["removedCount"],
            expected["messages"]["removedCount"]
        );
        assert!(explicit["results"]["selectedBytes"].as_u64().unwrap() > 0);
        assert_eq!(
            explicit["results"]["removedBytes"],
            if dry {
                json!(0)
            } else {
                explicit["results"]["selectedBytes"].clone()
            }
        );
        // Noko's own fields remain.
        assert_eq!(value["results"]["selectedFamilies"], 1);
        assert_eq!(value["results"]["deletedFamilies"], u8::from(!dry));
        assert_eq!(
            explicit["reclamation"].as_array().unwrap().len(),
            usize::from(!dry)
        );
    }
    let remaining: i64 = noko_sqlitex::turso::Database::open(
        env.database_path(),
        noko_sqlitex::turso::OpenMode::StrictReadOnly,
        &noko_sqlitex::turso::SqliteOptions::read_only_default(),
        tokio_util::sync::CancellationToken::new(),
    )
    .unwrap()
    .connection()
    .query_row(
        "SELECT count(*) FROM workflow_runtime_snapshots",
        (),
        |row| row.get(0),
    )
    .unwrap();
    assert_eq!(remaining, 0);
}

#[test]
fn scope_selects_stores_and_reports_protected_families() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let configured = env.root().join("sessions");
    store(
        &configured,
        &[
            ("done", SessionStatus::Completed),
            ("live", SessionStatus::Running),
        ],
    );
    let database = configured.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    let run = |dry: bool| {
        let mut args = vec![
            "gc",
            "--scope",
            "user",
            "--results-max-age-days",
            "1",
            "--output",
            "json",
        ];
        if dry {
            args.push("--dry-run");
        }
        ok(&env.command().args(args).output().unwrap())
    };
    let preview = run(true);
    let entry = target(&preview, "user");
    assert_eq!(entry["results"]["selectedCount"], 1, "{entry}");
    assert_eq!(entry["results"]["removedCount"], 0);
    assert_eq!(
        entry["results"]["protected"],
        json!({"nonterminalOrConflictingStatus": 1})
    );
    assert_eq!(
        entry["results"]["protectedFamilies"],
        json!([{"rootId": "live", "reason": "nonterminalOrConflictingStatus"}])
    );
    assert_eq!(sessions(&configured), 2);
    let applied = run(false);
    assert_eq!(target(&applied, "user")["results"]["removedCount"], 1);
    assert_eq!(sessions(&configured), 1);
}

#[test]
fn keep_forever_override_fails_before_any_target_changes() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let project = env.root();
    let configured = project.join("sessions");
    store(&configured, &[("done", SessionStatus::Completed)]);
    let database = configured.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    private_dir(&project.join(".noko"));
    std::fs::write(
        project.join(".noko/config.json"),
        r#"{"retention":{"results":{"keepForever":true}}}"#,
    )
    .unwrap();
    let output = env
        .command()
        .args(["gc", "--scope", "all", "--results-max-age-days", "1"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("keepForever is enabled"));
    assert_eq!(sessions(&configured), 1);
}

#[test]
fn failed_target_is_reported_and_other_targets_still_run() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let home = env.home_dir();
    let project = env.root();
    let configured = project.join("sessions");
    store(&configured, &[("done", SessionStatus::Completed)]);
    let database = configured.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    private_dir(&home.join(".noko/nokoapp"));
    std::fs::write(home.join(".noko/nokoapp/logs"), b"not a directory").unwrap();
    let project_logs = project.join(".noko/logs");
    private_dir(&project_logs);
    let old = project_logs.join("old.log");
    std::fs::write(&old, b"old").unwrap();
    std::fs::File::open(&old)
        .unwrap()
        .set_times(std::fs::FileTimes::new().set_modified(std::time::UNIX_EPOCH))
        .unwrap();
    let output = env
        .command()
        .args([
            "gc",
            "--scope",
            "all",
            "--logs-max-age-days",
            "1",
            "--output",
            "json",
        ])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(1));
    let value = report(&output);
    assert_eq!(target(&value, "user")["status"], "failed");
    assert_eq!(target(&value, "project")["status"], "completed");
    assert!(!old.exists(), "{value}");
}

#[test]
fn recent_and_hidden_logs_are_counted_as_protected() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let project = env.root();
    let logs = project.join(".noko/logs");
    private_dir(&logs);
    std::fs::write(logs.join("recent.log"), b"recent").unwrap();
    std::fs::write(logs.join(".hidden"), b"hidden").unwrap();
    let value = ok(&env
        .command()
        .args(["gc", "--scope", "project", "--dry-run", "--output", "json"])
        .output()
        .unwrap());
    let logs = &target(&value, "project")["logs"];
    assert_eq!(
        logs["protected"],
        json!({"hidden": 1, "withinGraceWindow": 1})
    );
    assert_eq!(logs["beforeBytes"], 6);
    assert_eq!(logs["selectedCount"], 0);
}

/// Lay out a captured Riela 0.3.13 generation-13 store as Riela writes it.
fn riela_store(root: &Path, directory_mode: u32, database_mode: u32) -> PathBuf {
    let records = root.join("runtime-records");
    std::fs::create_dir_all(&records).unwrap();
    set_mode(root, directory_mode);
    set_mode(&records, directory_mode);
    let database = records.join("runtime-message-log.sqlite");
    let sql = std::fs::read_to_string(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/golden/interop/a-session/gen13.sql"),
    )
    .unwrap();
    // Riela writes with SQLite, which accepts the stored generated columns
    // Turso refuses; build the capture with the legacy SQLite engine.
    noko_sqlitex::Database::open(
        &database,
        noko_sqlitex::OpenMode::ReadWriteCreate,
        &noko_sqlitex::SqliteOptions::writable_default(),
        tokio_util::sync::CancellationToken::new(),
    )
    .unwrap()
    .connection()
    .execute_batch(&sql)
    .unwrap();
    set_mode(&database, database_mode);
    records
}

#[test]
fn riela_store_is_refused_with_a_typed_message_and_left_unchanged() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let records = riela_store(&env.root().join("sessions"), 0o755, 0o644);
    let database = records.join("runtime-message-log.sqlite");
    let before = std::fs::read(&database).unwrap();
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    for dry in [true, false] {
        let mut command = env.command();
        command.args([
            "gc",
            "--scope",
            "user",
            "--results-max-age-days",
            "1",
            "--output",
            "json",
        ]);
        if dry {
            command.arg("--dry-run");
        }
        let output = command.output().unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert_eq!(output.status.code(), Some(1), "{stderr}");
        assert!(
            stderr.contains("unsupported Riela session store layout (generation 13)"),
            "{stderr}"
        );
        assert!(
            stderr.contains("nothing was removed or migrated"),
            "{stderr}"
        );
        let value = report(&output);
        let user = target(&value, "user");
        assert_eq!(user["status"], "failed");
        assert_eq!(user["results"]["removedCount"], 0);
        assert_eq!(user["reclamation"], json!([]));
        assert_eq!(std::fs::read(&database).unwrap(), before);
        assert!(!records.join(".noko").exists());
    }
}

#[test]
fn riela_store_with_private_permissions_is_refused_without_migration() {
    // Turso cannot load Riela's stored generated columns, so even a private
    // Riela store fails closed instead of being migrated (D41-03 note 1).
    let env = common::config_db::IsolatedNokoEnv::new();
    let records = riela_store(&env.root().join("sessions"), 0o700, 0o600);
    let database = records.join("runtime-message-log.sqlite");
    let before = std::fs::read(&database).unwrap();
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    let listed = env
        .command()
        .args(["session", "list", "--output", "json"])
        .output()
        .unwrap();
    assert!(
        !listed.status.success(),
        "{}",
        String::from_utf8_lossy(&listed.stdout)
    );
    let output = env
        .command()
        .args(["gc", "--scope", "user", "--dry-run", "--output", "json"])
        .output()
        .unwrap();
    let value = report(&output);
    assert_eq!(target(&value, "user")["status"], "failed", "{value}");
    assert_eq!(std::fs::read(&database).unwrap(), before);
}

/// User and project stores, each holding one prunable session.
fn user_and_project(home: &Path, project: &Path) -> (PathBuf, PathBuf) {
    private_dir(&home.join(".noko"));
    private_dir(&home.join(".noko/nokoapp"));
    private_dir(&project.join(".noko"));
    let user = home.join(".noko/nokoapp/sessions");
    let local = project.join(".noko/sessions");
    for dir in [&user, &local] {
        store(dir, &[("done", SessionStatus::Completed)]);
    }
    (user, local)
}

fn config(base: &Path, retention: Value) {
    std::fs::write(
        base.join(".noko/config.json"),
        json!({ "retention": retention }).to_string(),
    )
    .unwrap();
}

#[test]
fn user_scope_ignores_project_keep_forever() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let home = env.home_dir();
    let project = env.root();
    let (user, local) = user_and_project(home, project);
    let database = user.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    config(
        project,
        json!({"results": {"keepForever": true}, "logs": {"keepForever": true}}),
    );
    let value = ok(&env
        .command()
        .args([
            "gc",
            "--output",
            "json",
            "--scope",
            "user",
            "--results-max-age-days",
            "1",
        ])
        .output()
        .unwrap());
    assert_eq!([sessions(&user), sessions(&local)], [0, 1]);
    assert_eq!(value["results"]["state"], "active", "{value}");
    assert_eq!(value["logs"]["state"], "active", "{value}");
}

#[test]
fn project_scope_ignores_home_keep_forever_that_the_project_replaces() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let home = env.home_dir();
    let project = env.root();
    let (user, local) = user_and_project(home, project);
    let database = local.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    config(home, json!({"results": {"keepForever": true}}));
    config(
        project,
        json!({"results": {"keepForever": false, "maxAgeDays": 30}}),
    );
    ok(&env
        .command()
        .args([
            "gc",
            "--output",
            "json",
            "--scope",
            "project",
            "--results-max-age-days",
            "1",
        ])
        .output()
        .unwrap());
    assert_eq!([sessions(&user), sessions(&local)], [1, 0]);
}

#[test]
fn empty_messages_settings_follow_results() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let project = env.root();
    let local = project.join("sessions");
    store(&local, &[("done", SessionStatus::Completed)]);
    let configured_database = local.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", configured_database.to_string_lossy()),
    ));
    private_dir(&project.join(".noko"));
    let database = local.join("runtime-message-log.sqlite");
    noko_store_sqlite::schema::open_live_writable(&database)
        .unwrap()
        .connection()
        .execute_batch(
            "CREATE TABLE workflow_messages(workflow_execution_id TEXT, payload_json TEXT, \
             artifact_refs_json TEXT, created_at TEXT); \
             INSERT INTO workflow_messages VALUES('done','payload','[]','1970-01-01 00:00:01');",
        )
        .unwrap();
    config(project, json!({"messages": {}}));
    let value = ok(&env
        .command()
        .args([
            "gc",
            "--output",
            "json",
            "--scope",
            "project",
            "--results-max-age-days",
            "1",
        ])
        .output()
        .unwrap());
    assert_eq!(value["messages"]["state"], "followsResults", "{value}");
    assert_eq!(sessions(&local), 0);
    let messages: i64 = noko_sqlitex::turso::Database::open(
        &database,
        noko_sqlitex::turso::OpenMode::StrictReadOnly,
        &noko_sqlitex::turso::SqliteOptions::read_only_default(),
        tokio_util::sync::CancellationToken::new(),
    )
    .unwrap()
    .connection()
    .query_row("SELECT count(*) FROM workflow_messages", (), |r| r.get(0))
    .unwrap();
    assert_eq!(messages, 0);
}

#[test]
fn failed_logs_step_keeps_its_policy_in_the_report() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let project = env.root();
    private_dir(&project.join(".noko"));
    std::fs::write(project.join(".noko/logs"), b"not a directory").unwrap();
    let output = env
        .command()
        .args(["gc", "--output", "json", "--scope", "project"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(1));
    let value = report(&output);
    let entry = target(&value, "project");
    assert_eq!(entry["status"], "failed", "{value}");
    assert_eq!(entry["logs"]["state"], "active");
    assert_eq!(entry["logs"]["policy"], json!({"maxAgeDays": 30}));
    assert_eq!(entry["logs"]["policySource"], "default");
}

#[test]
fn absent_store_reports_a_policy_for_results_but_not_messages() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let project = env.root();
    private_dir(&project.join(".noko"));
    let value = ok(&env
        .command()
        .args([
            "gc",
            "--output",
            "json",
            "--scope",
            "project",
            "--messages-max-age-days",
            "1",
        ])
        .output()
        .unwrap());
    let entry = target(&value, "project");
    assert_eq!(entry["messages"]["state"], "active", "{value}");
    assert_eq!(entry["messages"]["policySource"], "override");
    assert!(entry["messages"].get("policy").is_none(), "{value}");
    assert_eq!(entry["results"]["state"], "active");
    assert_eq!(entry["results"]["policy"], json!({"maxAgeDays": 30}));
}

#[test]
fn malformed_project_config_fails_user_scope_before_any_deletion() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let project = env.root();
    let user = env.root().join("sessions");
    store(&user, &[("done", SessionStatus::Completed)]);
    let database = user.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    private_dir(&project.join(".noko"));
    std::fs::write(project.join(".noko/config.json"), b"{not json").unwrap();
    let output = env
        .command()
        .args(["gc", "--scope", "user", "--results-max-age-days", "1"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("configuration JSON failed"),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(sessions(&user), 1);
}

fn kinds(report: &Value) -> Vec<&str> {
    report["targets"]
        .as_array()
        .unwrap()
        .iter()
        .map(|target| target["kind"].as_str().unwrap())
        .collect()
}

fn assert_explicit_store_rejected(scope: &[&str]) {
    let env = common::config_db::IsolatedNokoEnv::new();
    let configured = env.root().join("configured");
    let other = env.root().join("other");
    store(&configured, &[("done", SessionStatus::Completed)]);
    store(&other, &[("done", SessionStatus::Completed)]);
    let database = configured.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    let mut args = vec!["gc"];
    args.extend_from_slice(scope);
    args.extend(["--session-store", "other", "--results-max-age-days", "1"]);
    let output = env.command().args(args).output().unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("--session-store"));
    assert_eq!([sessions(&configured), sessions(&other)], [1, 1]);
}

#[test]
fn explicit_store_without_scope_is_rejected() {
    assert_explicit_store_rejected(&[]);
}

#[test]
fn explicit_store_with_scope_all_is_rejected() {
    assert_explicit_store_rejected(&["--scope", "all"]);
}

/// A rejected explicit project store cannot mutate configured data or project logs.
#[test]
fn explicit_project_store_is_rejected_and_leaves_logs() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let configured = env.root().join("sessions");
    store(&configured, &[("done", SessionStatus::Completed)]);
    let database = configured.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    let logs = env.root().join(".noko/logs");
    private_dir(&logs);
    let old = logs.join("old.log");
    std::fs::write(&old, b"old").unwrap();
    std::fs::File::open(&old)
        .unwrap()
        .set_times(std::fs::FileTimes::new().set_modified(std::time::UNIX_EPOCH))
        .unwrap();
    let output = env
        .command()
        .args(["gc", "--session-store", ".noko/sessions"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("--session-store"));
    assert_eq!(sessions(&configured), 1);
    assert!(old.exists());
}

#[test]
fn missing_explicit_store_is_rejected_without_deletion() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let configured = env.root().join("sessions");
    store(&configured, &[("done", SessionStatus::Completed)]);
    let database = configured.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    let output = env
        .command()
        .args([
            "gc",
            "--session-store",
            "mistyped",
            "--results-max-age-days",
            "1",
        ])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("--session-store"));
    assert_eq!(sessions(&configured), 1);
}

#[test]
fn empty_explicit_store_is_rejected_instead_of_widening() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let configured = env.root().join("sessions");
    store(&configured, &[("done", SessionStatus::Completed)]);
    let database = configured.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    let output = env
        .command()
        .args(["gc", "--session-store", "", "--results-max-age-days", "1"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("--session-store"),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(sessions(&configured), 1);
}

/// A session artifact directory with one file.
fn artifact(root: &Path, session_id: &str) -> PathBuf {
    private_dir(root);
    let directory = root.join(session_id);
    private_dir(&directory);
    let file = directory.join("result");
    std::fs::write(&file, b"keep").unwrap();
    file
}

#[test]
fn configured_store_prune_keeps_artifacts_owned_by_another_store() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let configured = env.root().join("sessions");
    store(&configured, &[("shared", SessionStatus::Completed)]);
    let database = configured.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    let owned = artifact(env.artifact_root(), "shared");
    cli_gc_support::mark(&owned, "shared", &env.root().join("other"));
    let args = [
        "gc",
        "--scope",
        "user",
        "--results-max-age-days",
        "1",
        "--output",
        "json",
    ];
    let preview = ok(&env.command().args(args).arg("--dry-run").output().unwrap());
    let applied = ok(&env.command().args(args).output().unwrap());
    assert_eq!(std::fs::read(&owned).unwrap(), b"keep");
    let skipped = cli_gc_support::skipped(&owned, "shared", "artifactOwnedByAnotherStore");
    for value in [&preview, &applied] {
        assert_eq!(
            target(value, "user")["skippedArtifacts"],
            skipped,
            "{value}"
        );
    }
    assert_eq!(target(&applied, "user")["results"]["removedCount"], 1);
    assert_eq!(
        target(&applied, "user")["results"]["pendingCleanupCount"],
        1
    );
    assert_eq!(sessions(&configured), 0);
}

#[test]
fn bound_artifact_directories_are_still_removed() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let configured = env.root().join("sessions");
    store(&configured, &[("done", SessionStatus::Completed)]);
    let database = configured.join("runtime-message-log.sqlite");
    env.set_config(&env.default_config_toml().replace(
        &format!("database = {:?}", env.database_path().to_string_lossy()),
        &format!("database = {:?}", database.to_string_lossy()),
    ));
    let owned = artifact(env.artifact_root(), "done");
    let value = ok(&env
        .command()
        .args([
            "gc",
            "--scope",
            "user",
            "--results-max-age-days",
            "1",
            "--output",
            "json",
        ])
        .output()
        .unwrap());
    assert_eq!(kinds(&value), ["user"], "{value}");
    assert!(target(&value, "user").get("skippedArtifacts").is_none());
    assert!(!owned.exists());
    assert_eq!(sessions(&configured), 0);
}

/// Each target is judged against the log byte cap on its own.
#[test]
fn top_level_log_cap_is_judged_per_target() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let home = env.home_dir();
    let project = env.root();
    let user = home.join(".noko/nokoapp/logs");
    let local = project.join(".noko/logs");
    private_dir(&home.join(".noko"));
    private_dir(&home.join(".noko/nokoapp"));
    private_dir(&user);
    private_dir(&project.join(".noko"));
    private_dir(&local);
    std::fs::write(user.join("recent.log"), [b'u'; 60]).unwrap();
    std::fs::write(local.join("recent.log"), [b'p'; 60]).unwrap();
    let run = || {
        ok(&env
            .command()
            .args([
                "gc",
                "--output",
                "json",
                "--logs-max-total-bytes",
                "100",
                "--dry-run",
            ])
            .output()
            .unwrap())
    };
    // Together the targets exceed the cap, but neither does alone.
    let value = run();
    assert_eq!(value["logs"]["remainingBytes"], 120, "{value}");
    assert_eq!(value["logs"]["capAchieved"], true, "{value}");
    // The first target misses its cap and the later one does not.
    std::fs::write(user.join("recent.log"), [b'u'; 101]).unwrap();
    let value = run();
    assert_eq!(kinds(&value), ["user", "project"], "{value}");
    assert_eq!(target(&value, "user")["logs"]["capAchieved"], false);
    assert_eq!(target(&value, "project")["logs"]["capAchieved"], true);
    assert_eq!(value["logs"]["capAchieved"], false, "{value}");
}
