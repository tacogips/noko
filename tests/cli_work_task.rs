#![forbid(unsafe_code)]

mod common;

mod work_task_support;

use work_task_support::seed_store as seed;

fn isolated_seed_with_task(
    env: &common::config_db::IsolatedNokoEnv,
    ready: bool,
    handovers: usize,
) -> std::path::PathBuf {
    let store = seed(env.root(), ready, handovers);
    let database = store.join("runtime-message-log.sqlite");
    let config = env.default_config_toml().replace(
        &format!(
            "database = {:?}",
            env.database_path().to_string_lossy().as_ref()
        ),
        &format!("database = {:?}", database.to_string_lossy().as_ref()),
    );
    env.set_config(&config);
    if ready {
        let db = noko_store_sqlite::schema::open(&store).unwrap();
        let payload: String = db
            .connection()
            .query_row(
                "SELECT payload_json FROM work_tasks WHERE id='task-1'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let mut task: noko_work::task::Task = serde_json::from_str(&payload).unwrap();
        if let Some(noko_work::model::TaskPlan::Workflow { workflow }) = &mut task.plan {
            workflow.workflow_definition_dir = None;
        }
        db.connection()
            .execute(
                "UPDATE work_tasks SET payload_json=?1 WHERE id='task-1'",
                [serde_json::to_string(&task).unwrap()],
            )
            .unwrap();
        drop(db);
        env.register_workflow_path(&env.root().join("fixture"));
    }
    store
}

fn isolated_seed(env: &common::config_db::IsolatedNokoEnv) -> std::path::PathBuf {
    isolated_seed_with_task(env, false, 0)
}

#[test]
fn task_read_missing_store_has_no_effect() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let result = env.command().args(["task", "list"]).output().unwrap();
    assert!(result.status.success(), "{result:?}");
    assert!(!env.database_path().exists());
}

#[test]
fn task_list_json_envelopes_real_rows() {
    let env = common::config_db::IsolatedNokoEnv::new();
    isolated_seed(&env);
    let output = env
        .command()
        .args(["task", "list", "--output", "json"])
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["tasks"].as_array().unwrap().len(), 1);
    assert!(value["tasks"][0].to_string().contains("task-1"));
}

#[test]
fn task_list_validates_and_applies_limit() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let store = isolated_seed(&env);
    let db = noko_store_sqlite::schema::open(&store).unwrap();
    db.connection().execute(
        "INSERT INTO work_tasks SELECT 'task-2', intent_id, version, fence, state, payload_json FROM work_tasks WHERE id='task-1'",
        [],
    ).unwrap();
    for limit in ["not-a-number", "0", "-1"] {
        let output = env
            .command()
            .args(["task", "list", "--limit", limit])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{limit}: {output:?}");
    }
    let output = env
        .command()
        .args(["task", "list", "--output", "json", "--limit", "1"])
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["tasks"].as_array().unwrap().len(), 1);
}

#[test]
fn task_takeover_token_from_env_only() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let result = env
        .command()
        .args([
            "task",
            "takeover",
            "task-1",
            "--auth-token",
            "synthetic-secret",
        ])
        .output()
        .unwrap();
    assert_eq!(result.status.code(), Some(2));
    assert!(!String::from_utf8_lossy(&result.stderr).contains("synthetic-secret"));
    let missing = env
        .command()
        .args([
            "task",
            "takeover",
            "task-1",
            "--auth-token-env",
            "NOKO_TEST_MISSING_TOKEN",
        ])
        .env_remove("NOKO_TEST_MISSING_TOKEN")
        .output()
        .unwrap();
    assert!(!missing.status.success());
}

#[test]
fn task_paths_match_catalog() {
    use noko_surface::{Binding, catalog};
    let mut paths = Vec::new();
    for operation in catalog() {
        for binding in operation.bindings {
            let Binding::Cli { path, .. } = binding else {
                continue;
            };
            let Some(action) = path.strip_prefix("noko task ") else {
                continue;
            };
            let env = common::config_db::IsolatedNokoEnv::new();
            isolated_seed(&env);
            let mut args = vec!["task", action];
            if ["show", "run", "decide", "handover", "takeover", "answer"].contains(&action) {
                args.push("task-1");
            }
            match action {
                "decide" => args.extend(["--accept", "--expected-version", "1"]),
                "answer" => args.extend(["--question", "question-1", "--use-default"]),

                "serve" => args.extend(["--endpoint", "http://127.0.0.1:1/graphql", "--once"]),
                "reconcile" => args.extend(["--expired-leases", "--dry-run"]),
                _ => {}
            }
            let output = env.command().args(&args).output().unwrap();
            let stdout = String::from_utf8_lossy(&output.stdout);
            let stderr = String::from_utf8_lossy(&output.stderr);
            match action {
                "list" | "show" => {
                    assert!(output.status.success(), "{path}: {stderr}");
                    assert!(stdout.contains("task-1"), "{path}: {stdout}");
                }
                "handovers" | "reconcile" => assert!(output.status.success(), "{path}: {stderr}"),
                "run" => {
                    assert_eq!(output.status.code(), Some(1), "{path}: {stderr}");
                    assert!(stderr.contains("not runnable"), "{path}: {stderr}");
                }
                "takeover" | "serve" => {
                    assert_eq!(output.status.code(), Some(2), "{path}: {stderr}")
                }
                "decide" => {
                    assert!(!output.status.success(), "{path}: {stdout}");
                    assert!(
                        stderr.contains("Query returned no rows"),
                        "{path}: {stderr}"
                    );
                }
                "handover" => {
                    assert!(!output.status.success(), "{path}: {stdout}");
                    assert!(
                        stderr.contains("handover request requires a running attempt"),
                        "{path}: {stderr}"
                    );
                }
                "answer" => {
                    assert!(!output.status.success(), "{path}: {stdout}");
                    assert!(stderr.contains("handover not found"), "{path}: {stderr}");
                }
                _ => unreachable!(),
            }
            paths.push(action);
        }
    }
    paths.sort_unstable();
    assert_eq!(
        paths,
        [
            "answer",
            "decide",
            "handover",
            "handovers",
            "list",
            "reconcile",
            "run",
            "serve",
            "show",
            "takeover"
        ]
    );
}

fn snapshot(root: &std::path::Path) -> Vec<(std::path::PathBuf, Vec<u8>, std::time::SystemTime)> {
    fn visit(
        root: &std::path::Path,
        path: &std::path::Path,
        files: &mut Vec<(std::path::PathBuf, Vec<u8>, std::time::SystemTime)>,
    ) {
        for entry in std::fs::read_dir(path).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                files.push((
                    path.strip_prefix(root).unwrap().to_owned(),
                    Vec::new(),
                    std::fs::metadata(&path).unwrap().modified().unwrap(),
                ));
                visit(root, &path, files);
            } else {
                files.push((
                    path.strip_prefix(root).unwrap().to_owned(),
                    std::fs::read(&path).unwrap(),
                    std::fs::metadata(&path).unwrap().modified().unwrap(),
                ));
            }
        }
    }
    let mut files = vec![(
        std::path::PathBuf::new(),
        Vec::new(),
        std::fs::metadata(root).unwrap().modified().unwrap(),
    )];
    visit(root, root, &mut files);
    files.sort_by(|a, b| a.0.cmp(&b.0));
    files
}

#[test]
fn task_run_dry_run_no_effect() {
    let env = common::config_db::IsolatedNokoEnv::new();
    isolated_seed(&env);
    let before = snapshot(env.root());
    let output = env
        .command()
        .args(["task", "run", "task-1", "--dry-run"])
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    assert_eq!(snapshot(env.root()), before);
}

#[test]
fn task_mutations_missing_store_have_no_effect() {
    let env = common::config_db::IsolatedNokoEnv::new();
    for args in [
        vec!["decide", "task-1", "--accept", "--expected-version", "1"],
        vec!["handover", "task-1"],
        vec![
            "answer",
            "task-1",
            "--question",
            "question-1",
            "--use-default",
        ],
    ] {
        let mut command = vec!["task"];
        command.extend(args);
        let output = env.command().args(&command).output().unwrap();
        assert!(!output.status.success(), "{command:?}: {output:?}");
        assert!(
            !env.database_path().exists(),
            "{command:?} created the store"
        );
    }
}

#[test]
fn task_run_completes_ready_task() {
    let env = common::config_db::IsolatedNokoEnv::new();
    isolated_seed_with_task(&env, true, 0);
    let output = env
        .command()
        .args(["task", "run", "task-1"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    let show = env
        .command()
        .args(["task", "show", "task-1"])
        .output()
        .unwrap();
    assert!(
        serde_json::from_slice::<serde_json::Value>(&show.stdout).unwrap()["state"] == "succeeded",
        "{show:?}"
    );
}

#[test]
fn task_handover_suspended_exit_5() {
    let env = common::config_db::IsolatedNokoEnv::new();
    isolated_seed_with_task(&env, true, 1);
    let result = env
        .command()
        .args(["task", "run", "task-1"])
        .output()
        .unwrap();
    assert_eq!(result.status.code(), Some(5), "{result:?}");
    let text = String::from_utf8(result.stdout).unwrap();
    let value = text
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .find(|value| value["handoverId"].is_string())
        .unwrap();
    let id = value["handoverId"].as_str().unwrap();
    let output = env.command().args(["task", "handovers"]).output().unwrap();
    assert!(output.status.success(), "{output:?}");
    assert!(String::from_utf8_lossy(&output.stdout).contains(id));
    let output = env
        .command()
        .args(["task", "handovers", "--output", "json"])
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["handovers"][0]["id"], id);
}

#[test]
fn task_run_rejects_draft_task() {
    let env = common::config_db::IsolatedNokoEnv::new();
    let store = isolated_seed(&env);
    let before = snapshot(&store);
    let output = env
        .command()
        .args(["task", "run", "task-1"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    assert!(String::from_utf8_lossy(&output.stderr).contains("task is not runnable"));
    assert_eq!(snapshot(&store), before);
}
