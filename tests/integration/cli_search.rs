use noko_tasks::{CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskStore, WorkItemKind};
use std::{
    path::Path,
    process::{Command, Output},
    sync::Arc,
};

fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", home.canonicalize().unwrap())
        .current_dir(home)
        .output()
        .unwrap()
}

fn success(output: Output) -> String {
    assert!(output.status.success(), "{output:?}");
    String::from_utf8(output.stdout).unwrap()
}

fn fixture() -> tempfile::TempDir {
    let home = tempfile::tempdir().unwrap();
    success(run(home.path(), &["knowledge", "list"]));
    let dir = home
        .path()
        .canonicalize()
        .unwrap()
        .join(".noko/nokoapp/tasks");
    std::fs::create_dir_all(&dir).unwrap();
    let tasks = SqliteTaskStore::open(&dir.join("tasks.sqlite"), Arc::new(noko_clock::SystemClock))
        .unwrap();
    tasks
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "quartzneedle task".into(),
            parent: None,
            status: KanbanStatus::Todo,
        })
        .unwrap();
    drop(tasks);
    let file = home.path().join("note.md");
    std::fs::write(&file, "# quartzneedle note\n日本語の検索資料").unwrap();
    success(run(
        home.path(),
        &[
            "knowledge",
            "add",
            "--library",
            "lib",
            "--notebook",
            "book",
            "--file",
            file.to_str().unwrap(),
        ],
    ));
    home
}

fn json(home: &Path, args: &[&str]) -> serde_json::Value {
    serde_json::from_str(&success(run(home, args))).unwrap()
}

#[test]
fn search_scope_tasks_only() {
    let home = fixture();
    let result = json(
        home.path(),
        &[
            "search",
            "quartzneedle",
            "--scope",
            "tasks",
            "--output",
            "json",
        ],
    );
    let hits = result["results"].as_array().unwrap();
    assert_eq!(hits.len(), 1, "{result}");
    assert!(hits[0]["doc_key"].as_str().unwrap().starts_with("item:"));
}

#[test]
fn search_limit_out_of_range_usage() {
    let home = tempfile::tempdir().unwrap();
    for limit in ["0", "51", "-1"] {
        let output = run(home.path(), &["search", "query", "--limit", limit]);
        assert_eq!(output.status.code(), Some(2), "{limit}: {output:?}");
    }
}

#[test]
fn search_unknown_topic_returns_empty() {
    let home = fixture();
    let result = json(
        home.path(),
        &[
            "search",
            "quartzneedle",
            "--topic",
            "unknown",
            "--output",
            "json",
        ],
    );
    assert_eq!(result, serde_json::json!({"results": []}));
}

#[test]
fn search_json_schema_stable() {
    let home = fixture();
    let args = ["search", "quartzneedle", "--output", "json"];
    let first = json(home.path(), &args);
    assert_eq!(first, json(home.path(), &args));
    let hits = first["results"].as_array().unwrap();
    assert_eq!(hits.len(), 2, "{first}");
    for (i, hit) in hits.iter().enumerate() {
        let object = hit.as_object().unwrap();
        let keys: Vec<_> = object.keys().map(String::as_str).collect();
        assert_eq!(keys, ["doc_key", "rank", "snippet", "title"]);
        assert_eq!(hit["rank"].as_u64(), Some((i + 1) as u64));
        for key in ["doc_key", "snippet", "title"] {
            assert!(hit[key].is_string());
        }
    }
}

#[test]
fn search_cjk_query_matches() {
    let home = fixture();
    let result = json(home.path(), &["search", "日本語", "--output", "json"]);
    assert!(
        !result["results"].as_array().unwrap().is_empty(),
        "{result}"
    );
}

#[test]
fn search_joins_query_words_and_accepts_dash_after_separator() {
    let home = fixture();
    let joined = json(
        home.path(),
        &["search", "quartzneedle", "task", "--output", "json"],
    );
    assert!(
        joined["results"]
            .as_array()
            .unwrap()
            .iter()
            .any(|hit| hit["title"] == "quartzneedle task")
    );
    let dash = run(
        home.path(),
        &["search", "--output", "json", "--", "-quartzneedle"],
    );
    assert!(dash.status.success(), "{dash:?}");
}

#[test]
fn task_search_has_a_bounded_snippet() {
    let home = fixture();
    let result = json(
        home.path(),
        &[
            "search",
            "quartzneedle",
            "--scope",
            "tasks",
            "--output",
            "json",
        ],
    );
    let snippet = result["results"][0]["snippet"].as_str().unwrap();
    assert!(snippet.contains("quartzneedle task"));
    assert!(snippet.chars().count() <= 200);
}
