#![forbid(unsafe_code)]

mod common;

use chrono::{TimeZone, Utc};
use common::config_db::IsolatedNokoEnv;
use noko_session::{SessionId, SessionSnapshot, SessionStatus};
use noko_store_sqlite::SqliteStore;
use noko_workflow::model::WorkflowId;
use std::{path::Path, process::Output};

fn run(env: &IsolatedNokoEnv, args: &[&str]) -> Output {
    env.command().args(args).output().unwrap()
}

fn success(output: &Output) {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn fixture(env: &IsolatedNokoEnv) -> std::path::PathBuf {
    let dir = env.root().join("sessions");
    std::fs::create_dir(&dir).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let database = noko_store_sqlite::schema::open(&dir).unwrap();
    let store = SqliteStore::from_database(database);
    let time = Utc.timestamp_opt(1, 0).unwrap();
    for (id, status) in [
        ("completed", SessionStatus::Completed),
        ("running", SessionStatus::Running),
    ] {
        let snapshot = SessionSnapshot {
            session_id: SessionId::new(id).unwrap(),
            root_session_id: SessionId::new(id).unwrap(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("fixture").unwrap(),
            status,
            failure_kind: None,
            current_step_id: None,
            created_at: time,
            updated_at: time,
            executions: vec![],
            messages: vec![],
            variables: serde_json::json!({}),
            recovery_lineage: None,
            metadata: serde_json::json!({}),
        };
        store
            .create_owned_snapshot(&snapshot, noko_workflow::LOCAL_OWNER, "fixture")
            .unwrap();
    }
    drop(store);
    let handle =
        noko_store_sqlite::schema::open_live_writable(&dir.join("runtime-message-log.sqlite"))
            .unwrap();
    handle.connection().execute_batch("CREATE TABLE workflow_messages(workflow_execution_id TEXT, payload_json TEXT, artifact_refs_json TEXT, created_at TEXT); INSERT INTO workflow_messages VALUES('completed','payload','[]','1970-01-01 00:00:01'),('running','payload','[]','1970-01-01 00:00:01'); CREATE TABLE workflow_message_payload_index(workflow_execution_id TEXT); INSERT INTO workflow_message_payload_index VALUES('completed'),('running');").unwrap();
    drop(handle);
    let database = dir.join("runtime-message-log.sqlite");
    let config = env.default_config_toml().replace(
        &format!(
            "database = {:?}",
            env.database_path().to_string_lossy().as_ref()
        ),
        &format!("database = {:?}", database.to_string_lossy().as_ref()),
    );
    env.set_config(&config);
    dir
}

fn count(store: &Path, table: &str, id: &str) -> i64 {
    let handle = noko_sqlitex::turso::Database::open(
        &store.join("runtime-message-log.sqlite"),
        noko_sqlitex::turso::OpenMode::StrictReadOnly,
        &noko_sqlitex::turso::SqliteOptions::read_only_default(),
        tokio_util::sync::CancellationToken::new(),
    )
    .unwrap();
    let connection = handle.connection();
    let column = if table == "workflow_runtime_snapshots" {
        "session_id"
    } else {
        "workflow_execution_id"
    };
    connection
        .query_row(
            &format!("SELECT count(*) FROM {table} WHERE {column}=?1"),
            noko_sqlitex::turso::params![id],
            |row| row.get(0),
        )
        .unwrap()
}

#[test]
fn retention_flag_bounds_are_validated() {
    let env = IsolatedNokoEnv::new();
    for family in ["results", "messages", "logs"] {
        for (suffix, max, bad) in [
            ("max-age-days", "36500", vec!["0", "36501", "bad"]),
            (
                "max-total-bytes",
                "1125899906842624",
                vec!["0", "1125899906842625", "bad"],
            ),
        ] {
            let flag = format!("--{family}-{suffix}");
            for value in bad {
                let output = run(&env, &["gc", &flag, value, "--dry-run"]);
                assert_eq!(output.status.code(), Some(2), "{flag}={value}");
                assert!(
                    String::from_utf8_lossy(&output.stderr)
                        .contains(&format!("{flag} must be an integer between 1 and {max}")),
                    "{flag}={value}: {}",
                    String::from_utf8_lossy(&output.stderr)
                );
            }
        }
    }
    success(&run(
        &env,
        &["gc", "--results-max-age-days", "36500", "--dry-run"],
    ));
}

#[test]
fn result_retention_preview_apply_and_running_protection() {
    let env = IsolatedNokoEnv::new();
    let store = fixture(&env);
    let args = ["gc", "--results-max-age-days", "1", "--output", "json"];
    let mut preview_args = args.to_vec();
    preview_args.push("--dry-run");
    let output = run(&env, &preview_args);
    success(&output);
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    for key in ["results", "messages", "logs"] {
        assert!(report[key].is_object(), "{report}");
    }
    assert_eq!(report["results"]["selectedFamilies"], 1);
    assert_eq!(report["results"]["protectedFamilies"], 1);
    assert_eq!(report["results"]["deletedFamilies"], 0);
    assert_eq!(count(&store, "workflow_runtime_snapshots", "completed"), 1);
    assert_eq!(count(&store, "workflow_messages", "completed"), 1);
    let output = run(&env, &args);
    success(&output);
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["results"]["selectedFamilies"], 1);
    assert_eq!(report["results"]["protectedFamilies"], 1);
    assert_eq!(report["results"]["deletedFamilies"], 1);
    assert_eq!(count(&store, "workflow_runtime_snapshots", "completed"), 0);
    assert_eq!(count(&store, "workflow_messages", "completed"), 0);
    assert_eq!(
        count(&store, "workflow_message_payload_index", "completed"),
        0
    );
    assert_eq!(count(&store, "workflow_runtime_snapshots", "running"), 1);
    assert_eq!(count(&store, "workflow_messages", "running"), 1);
}

#[test]
fn messages_retirement_blocks_resume_and_preserves_running() {
    let env = IsolatedNokoEnv::new();
    let store = fixture(&env);
    std::fs::create_dir_all(env.home_dir().join(".noko")).unwrap();
    std::fs::write(
        env.home_dir().join(".noko/config.json"),
        r#"{"retention":{"results":{"keepForever":true},"logs":{"keepForever":true}}}"#,
    )
    .unwrap();
    let args = ["gc", "--messages-max-age-days", "1", "--output", "json"];
    let mut preview_args = args.to_vec();
    preview_args.push("--dry-run");
    let output = run(&env, &preview_args);
    success(&output);
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["messages"]["selectedFamilies"], 1);
    assert_eq!(report["messages"]["protectedFamilies"], 1);
    assert_eq!(report["messages"]["deletedFamilies"], 0);
    assert_eq!(count(&store, "workflow_messages", "completed"), 1);
    let output = run(&env, &args);
    success(&output);
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["messages"]["deletedFamilies"], 1);
    assert_eq!(count(&store, "workflow_runtime_snapshots", "completed"), 1);
    assert_eq!(count(&store, "workflow_messages", "completed"), 0);
    assert_eq!(count(&store, "workflow_messages", "running"), 1);
    let output = run(&env, &["session", "resume", "completed"]);
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains("cannot resume session: session messages have been retired"),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn old_project_logs_are_previewed_then_removed() {
    let env = IsolatedNokoEnv::new();
    let project = env.root().join("project");
    let logs = project.join(".noko/logs");
    std::fs::create_dir_all(&logs).unwrap();
    let old = logs.join("old.log");
    let recent = logs.join("recent.log");
    std::fs::write(&old, b"old log").unwrap();
    std::fs::write(&recent, b"recent log").unwrap();
    std::fs::File::open(&old)
        .unwrap()
        .set_times(std::fs::FileTimes::new().set_modified(std::time::UNIX_EPOCH))
        .unwrap();
    let invoke = |dry: bool| {
        let mut command = env.command();
        command.current_dir(&project).args([
            "gc",
            "--scope",
            "project",
            "--logs-max-age-days",
            "1",
            "--output",
            "json",
        ]);
        if dry {
            command.arg("--dry-run");
        }
        command.output().unwrap()
    };
    let preview = invoke(true);
    success(&preview);
    let report: serde_json::Value = serde_json::from_slice(&preview.stdout).unwrap();
    assert_eq!(report["logs"]["selected"], 1);
    assert_eq!(report["logs"]["removed"], 0);
    assert!(old.exists() && recent.exists());
    let applied = invoke(false);
    success(&applied);
    let report: serde_json::Value = serde_json::from_slice(&applied.stdout).unwrap();
    assert_eq!(report["logs"]["selected"], 1);
    assert_eq!(report["logs"]["removed"], 1);
    assert!(!old.exists());
    assert!(recent.exists());
}
