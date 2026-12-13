#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;

use config_db::IsolatedNokoEnv;
use noko_sqlitex::turso::params;
use std::{
    collections::BTreeSet,
    path::Path,
    process::{Command, Output},
};

fn command(home: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_noko"));
    for (key, _) in std::env::vars_os() {
        if key
            .to_str()
            .is_some_and(|name| name.starts_with("NOKO_") || name == "RIELA_GIT_EXECUTABLE")
        {
            command.env_remove(key);
        }
    }
    command
        .env("HOME", home)
        .env("XDG_CONFIG_HOME", home.join("xdg"))
        .current_dir(home);
    command
}

fn run(home: &Path, args: &[&str]) -> Output {
    let home = home.canonicalize().unwrap();
    command(&home)
        .env("NOKO_STATE_DIR", home.join("state-dir"))
        .env("NOKO_SPECIALIST_TEST_RUNNER", "1")
        .current_dir(&home)
        .args(args)
        .output()
        .expect("run noko")
}

fn json(home: &Path, args: &[&str]) -> serde_json::Value {
    let output = run(home, args);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

struct TestHome(IsolatedNokoEnv);

impl TestHome {
    fn path(&self) -> &Path {
        self.0.root()
    }
}

fn fixture() -> TestHome {
    let home = TestHome(IsolatedNokoEnv::new());
    std::fs::write(home.path().join("config.json"), "{} ").unwrap();
    home
}

fn register_workflow(home: &Path) {
    let workflow = home.join("workflow-fixture");
    std::fs::create_dir_all(&workflow).unwrap();
    std::fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"example","description":"hello world","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let output = run(
        home,
        &[
            "workflow",
            "register",
            "--overwrite",
            workflow.to_str().unwrap(),
        ],
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn submit(home: &Path) -> serde_json::Value {
    register_workflow(home);
    json(
        home,
        &["specialist", "catalog-refresh", "--working-dir", "."],
    );
    json(
        home,
        &[
            "specialist",
            "submit",
            "synthetic-task",
            "--workflow",
            "example",
            "--specialist-config",
            "config.json",
            "--state-root",
            "state",
            "--variables",
            "{\"sample\":1}",
        ],
    )
}

#[test]
fn specialist_paths_match_catalog() {
    let home = fixture();
    let entries: Vec<_> = noko::cli::inventory::cli_inventory()
        .into_iter()
        .filter(|(path, _)| path.starts_with("noko specialist "))
        .collect();
    let actual: BTreeSet<_> = entries.iter().map(|(path, _)| *path).collect();
    let expected: BTreeSet<_> = [
        "noko specialist catalog",
        "noko specialist catalog-refresh",
        "noko specialist submit",
        "noko specialist status",
        "noko specialist cancel",
        "noko specialist execute",
        "noko specialist reconcile",
        "noko specialist smoke",
        "noko specialist serve",
    ]
    .into_iter()
    .collect();
    assert_eq!(actual, expected);
    for (path, options) in entries {
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        args.push("--help");
        let output = run(home.path(), &args);
        assert!(
            output.status.success(),
            "{path}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let help = String::from_utf8(output.stdout).unwrap();
        for option in options {
            if path == "noko specialist serve"
                && ![
                    "--transport-config",
                    "--once",
                    "--cursor",
                    "--limit",
                    "--mock-scenario",
                    "--state-root",
                    "--working-dir",
                ]
                .contains(option)
            {
                continue;
            }
            assert!(help.contains(option), "{path}: missing {option}");
        }
    }
}

#[test]
fn specialist_catalog_refresh() {
    let home = fixture();
    register_workflow(home.path());
    let refreshed = json(
        home.path(),
        &[
            "specialist",
            "catalog-refresh",
            "--working-dir",
            ".",
            "--state-root",
            "state",
        ],
    );
    assert!(
        refreshed["cards"]
            .as_array()
            .unwrap()
            .iter()
            .any(|card| card["card"]["workflowId"] == "example")
    );
    let listed = json(
        home.path(),
        &["specialist", "catalog", "--working-dir", "."],
    );
    assert_eq!(listed["cards"], refreshed["cards"]);
    assert!(home.path().join(".noko/specialist-catalog.json").is_file());
}

#[test]
fn specialist_catalog() {
    let home = fixture();
    register_workflow(home.path());
    let refreshed = json(
        home.path(),
        &[
            "specialist",
            "catalog-refresh",
            "--working-dir",
            ".",
            "--state-root",
            "state",
        ],
    );
    let listed = json(
        home.path(),
        &[
            "specialist",
            "catalog",
            "--working-dir",
            ".",
            "--state-root",
            "state",
        ],
    );
    assert_eq!(listed["cards"], refreshed["cards"]);
    assert!(
        listed["cards"]
            .as_array()
            .unwrap()
            .iter()
            .any(|card| card["card"]["workflowId"] == "example")
    );
}

#[test]
fn specialist_catalog_missing_is_empty() {
    let home = fixture();
    let listed = json(home.path(), &["specialist", "catalog"]);
    assert_eq!(listed, serde_json::json!({"cards": []}));
}

#[test]
fn specialist_submit() {
    let home = fixture();
    let first = submit(home.path());
    assert_eq!(first["taskId"], "synthetic-task");
    assert_eq!(first["state"], "queued");
    assert_eq!(first["created"], true);
    assert_eq!(submit(home.path())["created"], false);
}

#[test]
fn specialist_status() {
    let home = fixture();
    submit(home.path());
    let task = json(
        home.path(),
        &[
            "specialist",
            "status",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    assert_eq!(task["taskId"], "synthetic-task");
    assert_eq!(task["state"], "queued");
    assert_eq!(task["version"], 0);
}

#[test]
fn specialist_cancel() {
    let home = fixture();
    submit(home.path());
    let cancelled = json(
        home.path(),
        &[
            "specialist",
            "cancel",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    assert_eq!(cancelled["state"], "cancel_requested");
    let task = json(
        home.path(),
        &[
            "specialist",
            "status",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    assert_eq!(task["state"], "cancel_requested");
    assert_eq!(task["version"], 1);
    assert_eq!(cancelled["version"], task["version"]);
}

#[test]
fn specialist_reconcile() {
    let home = fixture();
    let result = json(
        home.path(),
        &["specialist", "reconcile", "--state-root", "state"],
    );
    assert_eq!(result["fenced"], 0);
}

#[test]
fn specialist_smoke() {
    let home = fixture();
    let result = json(
        home.path(),
        &["specialist", "smoke", "--state-root", "state"],
    );
    assert_eq!(result["store"], "ok");
    assert_eq!(result["state"], "running");
    assert_eq!(result["version"], 2);
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&home.path().canonicalize().unwrap().join("state"))
            .unwrap(),
    );
    let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
    store
        .immediate(|tx| {
            for table in [
                "specialist_tasks",
                "specialist_outbox",
                "specialist_dispatches",
                "specialist_continuations",
            ] {
                let count: i64 = tx.connection().query_row(
                    &format!("SELECT count(*) FROM {table}"),
                    [],
                    |row| row.get(0),
                )?;
                assert_eq!(count, 0, "{table}");
            }
            Ok(())
        })
        .unwrap();
}

#[test]
fn specialist_execute() {
    let home = fixture();
    submit(home.path());
    let home_path = home.path().canonicalize().unwrap();
    let work = home_path.join("work");
    std::fs::create_dir(&work).unwrap();
    let output = command(&home_path)
        .env("NOKO_SPECIALIST_TEST_RUNNER", "1")
        .current_dir(&home_path)
        .args([
            "specialist",
            "execute",
            "synthetic-task",
            "--state-root",
            home_path.join("state").to_str().unwrap(),
            "--working-dir",
            "work",
        ])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["dispatchId"], "synthetic-task");
    assert_eq!(result["state"], "completed");
    assert_eq!(result["workingDir"], work.to_string_lossy().as_ref());
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&home_path.join("state")).unwrap(),
    );
    let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
    let state = store
        .immediate(|tx| {
            Ok(tx.connection().query_row(
                "SELECT state FROM specialist_dispatches WHERE dispatch_id='synthetic-task'",
                [],
                |row| row.get::<_, String>(0),
            )?)
        })
        .unwrap();
    assert_eq!(state, "completed");
    let task = json(
        home.path(),
        &[
            "specialist",
            "status",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    assert_eq!(task["state"], "completed");
}

#[test]
fn specialist_serve() {
    let home = fixture();
    let home_path = home.path().canonicalize().unwrap();
    std::fs::write(home.path().join("synthetic.json"), r#"{"provider":"mock","events":[{"id":"event1","taskId":"remote-task","principal":"mock","payload":{},"cursor":"1"}]}"#).unwrap();
    let result = json(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--mock-scenario",
            "synthetic.json",
        ],
    );
    assert_eq!(result["acceptedInbound"].as_array().unwrap().len(), 1);
    assert_eq!(result["executed"].as_array().unwrap().len(), 1);
    assert!(!result["deliveries"].as_array().unwrap().is_empty());
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&home_path.join(".noko/nokoapp/sessions")).unwrap(),
    );
    let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
    store.immediate(|tx| {
        let cursors: i64 = tx.connection().query_row(
            "SELECT count(*) FROM specialist_provider_cursors WHERE cursor='1'", [], |row| row.get(0),
        )?;
        assert_eq!(cursors, 1);
        let delivered: i64 = tx.connection().query_row(
            "SELECT count(*) FROM specialist_outbox WHERE task_id='remote-task' AND state='delivered'", [], |row| row.get(0),
        )?;
        assert!(delivered > 0);
        Ok(())
    }).unwrap();
    let status = json(home.path(), &["specialist", "status", "remote-task"]);
    assert_eq!(status["taskId"], "remote-task");
}

#[test]
fn specialist_serve_without_transport_runs_empty_pass() {
    let home = fixture();
    let output = run(home.path(), &["specialist", "serve", "--once"]);
    assert!(output.status.success());
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["mode"], "durable_supervised_lanes");
}

#[test]
fn specialist_serve_preserves_unrelated_requests() {
    let home = fixture();
    register_workflow(home.path());
    json(
        home.path(),
        &["specialist", "catalog-refresh", "--working-dir", "."],
    );
    json(
        home.path(),
        &[
            "specialist",
            "submit",
            "queued-task",
            "--workflow",
            "example",
            "--specialist-config",
            "config.json",
        ],
    );
    std::fs::write(
        home.path().join("empty.json"),
        r#"{"provider":"mock","events":[]}"#,
    )
    .unwrap();
    let result = json(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--mock-scenario",
            "empty.json",
        ],
    );
    assert_eq!(result["executed"].as_array().unwrap().len(), 0);
    assert_eq!(result["deliveries"].as_array().unwrap().len(), 0);
    let status = json(home.path(), &["specialist", "status", "queued-task"]);
    assert_eq!(status["state"], "queued");
}

#[test]
fn specialist_execute_without_test_runner() {
    let home = fixture();
    submit(home.path());
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&home.path().canonicalize().unwrap().join("state"))
            .unwrap(),
    );
    let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
    store
        .immediate(|tx| {
            tx.connection().execute(
                "UPDATE specialist_continuations SET payload='{}' WHERE task_id='synthetic-task'",
                [],
            )?;
            Ok(())
        })
        .unwrap();
    let output = command(home.path())
        .env_remove("NOKO_SPECIALIST_TEST_RUNNER")
        .current_dir(home.path())
        .args([
            "specialist",
            "execute",
            "synthetic-task",
            "--state-root",
            "state",
        ])
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("specialist request requires workflow")
    );
}

#[test]
fn specialist_execute_rejects_cancelled_task() {
    let home = fixture();
    submit(home.path());
    json(
        home.path(),
        &[
            "specialist",
            "cancel",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    let output = run(
        home.path(),
        &[
            "specialist",
            "execute",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("cancel_requested"));
}

#[test]
fn specialist_execute_rejects_running_and_recovery_dispatches() {
    for state in ["running", "recovery_required"] {
        let home = fixture();
        submit(home.path());
        json(
            home.path(),
            &[
                "specialist",
                "execute",
                "synthetic-task",
                "--state-root",
                "state",
            ],
        );
        let db = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&home.path().canonicalize().unwrap().join("state"))
                .unwrap(),
        );
        let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
        store
            .immediate(|tx| {
                tx.connection().execute(
                    "UPDATE specialist_tasks SET state='queued' WHERE task_id='synthetic-task'",
                    [],
                )?;
                tx.connection().execute(
                    "UPDATE specialist_dispatches SET state=?1 WHERE dispatch_id='synthetic-task'",
                    params![state],
                )?;
                Ok(())
            })
            .unwrap();
        let output = run(
            home.path(),
            &[
                "specialist",
                "execute",
                "synthetic-task",
                "--state-root",
                "state",
            ],
        );
        assert!(!output.status.success(), "{state}");
        assert!(String::from_utf8_lossy(&output.stderr).contains(state));
    }
}

#[test]
fn specialist_execute_rejects_running_task_with_prepared_dispatch() {
    let home = fixture();
    submit(home.path());
    json(
        home.path(),
        &[
            "specialist",
            "execute",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&home.path().canonicalize().unwrap().join("state"))
            .unwrap(),
    );
    let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
    store.immediate(|tx| {
        tx.connection().execute("UPDATE specialist_tasks SET state='running' WHERE task_id='synthetic-task'", [])?;
        tx.connection().execute("UPDATE specialist_dispatches SET state='prepared' WHERE dispatch_id='synthetic-task'", [])?;
        Ok(())
    }).unwrap();
    let output = run(
        home.path(),
        &[
            "specialist",
            "execute",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("running"));
}

#[test]
fn specialist_execute_rejects_another_workers_claim() {
    let home = fixture();
    submit(home.path());
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&home.path().canonicalize().unwrap().join("state"))
            .unwrap(),
    );
    let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
    store
        .immediate(|tx| {
            tx.connection().execute(
                "UPDATE specialist_tasks SET owner='other-worker' WHERE task_id='synthetic-task'",
                [],
            )?;
            Ok(())
        })
        .unwrap();
    let output = run(
        home.path(),
        &[
            "specialist",
            "execute",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    assert!(!output.status.success());
    let task = json(
        home.path(),
        &[
            "specialist",
            "status",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    assert_eq!(task["state"], "queued");
    assert_eq!(task["owner"], "other-worker");
}

#[test]
fn specialist_reconcile_keeps_interrupted_dispatch_fail_closed() {
    let home = fixture();
    submit(home.path());
    json(
        home.path(),
        &[
            "specialist",
            "execute",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&home.path().canonicalize().unwrap().join("state"))
            .unwrap(),
    );
    let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
    store.immediate(|tx| {
        tx.connection().execute("UPDATE specialist_tasks SET state='running' WHERE task_id='synthetic-task'", [])?;
        tx.connection().execute("UPDATE specialist_dispatches SET state='running' WHERE dispatch_id='synthetic-task'", [])?;
        Ok(())
    }).unwrap();
    let reconciliation = json(
        home.path(),
        &["specialist", "reconcile", "--state-root", "state"],
    );
    assert_eq!(reconciliation["runningDispatchesRequireRecovery"], 1);
    let output = run(
        home.path(),
        &[
            "specialist",
            "execute",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("running"));
    let task = json(
        home.path(),
        &[
            "specialist",
            "status",
            "synthetic-task",
            "--state-root",
            "state",
        ],
    );
    assert_eq!(task["state"], "running");
}

fn scenario(home: &Path) {
    std::fs::write(home.join("two.json"), r#"{"provider":"mock","events":[{"id":"e1","taskId":"task1","principal":"mock","payload":{},"cursor":"1"},{"id":"e2","taskId":"task2","principal":"mock","payload":{},"cursor":"2"}]}"#).unwrap();
}

#[test]
fn specialist_serve_requires_once() {
    let home = fixture();
    scenario(home.path());
    let output = run(
        home.path(),
        &["specialist", "serve", "--mock-scenario", "two.json"],
    );
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("--once"));
}

#[test]
fn specialist_serve_rejects_unknown_cursor() {
    let home = fixture();
    scenario(home.path());
    let output = run(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--mock-scenario",
            "two.json",
            "--cursor",
            "unknown",
        ],
    );
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("cursor"));
}

#[test]
fn specialist_serve_limit_and_cursor_resume() {
    let home = fixture();
    scenario(home.path());
    let args = [
        "specialist",
        "serve",
        "--once",
        "--mock-scenario",
        "two.json",
        "--limit",
        "1",
    ];
    let first = json(home.path(), &args);
    assert_eq!(first["acceptedInbound"].as_array().unwrap().len(), 1);
    assert_eq!(first["executed"].as_array().unwrap().len(), 1);
    let task = json(home.path(), &["specialist", "status", "task1"]);
    assert_eq!(task["state"], "completed");
    let missing = run(home.path(), &["specialist", "status", "task2"]);
    assert!(
        !missing.status.success(),
        "second task must not be ingested yet"
    );
    let second = json(home.path(), &args);
    assert_eq!(second["acceptedInbound"].as_array().unwrap().len(), 1);
    assert_eq!(second["executed"].as_array().unwrap().len(), 1);
    let third = json(home.path(), &args);
    assert_eq!(third["acceptedInbound"].as_array().unwrap().len(), 0);
    assert_eq!(third["executed"].as_array().unwrap().len(), 0);
}

#[test]
fn specialist_serve_cursors_are_isolated_by_scenario_path() {
    let home = fixture();
    scenario(home.path());
    std::fs::write(home.path().join("other.json"), r#"{"provider":"mock","events":[{"id":"e3","taskId":"task3","principal":"mock","payload":{},"cursor":"other"}]}"#).unwrap();
    let first = json(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--mock-scenario",
            "two.json",
            "--limit",
            "1",
        ],
    );
    assert_eq!(first["acceptedInbound"], serde_json::json!(["e1"]));
    let other = json(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--mock-scenario",
            "other.json",
        ],
    );
    assert_eq!(other["acceptedInbound"].as_array().unwrap().len(), 1);
    let resumed = json(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--mock-scenario",
            "two.json",
            "--limit",
            "1",
        ],
    );
    assert_eq!(resumed["acceptedInbound"], serde_json::json!(["e2"]));
}

#[test]
fn specialist_serve_runs_preflight_once_for_multiple_dispatches() {
    let home = fixture();
    scenario(home.path());
    let output = run(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--mock-scenario",
            "two.json",
        ],
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&output.stderr)
            .matches("using synthetic test-only specialist runner")
            .count(),
        1
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["executed"].as_array().unwrap().len(), 2);
}

#[test]
fn specialist_serve_rejects_unsupported_mock_option() {
    let home = fixture();
    scenario(home.path());
    let output = run(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--mock-scenario",
            "two.json",
            "--route",
            "ignored",
        ],
    );
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("unsupported in mock transport"));
}

#[test]
fn specialist_serve_without_test_runner() {
    let home = fixture();
    let home_path = home.path().canonicalize().unwrap();
    scenario(&home_path);
    let output = command(&home_path)
        .env_remove("NOKO_SPECIALIST_TEST_RUNNER")
        .current_dir(&home_path)
        .args([
            "specialist",
            "serve",
            "--once",
            "--mock-scenario",
            "two.json",
        ])
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("specialist request requires workflow")
    );
}
