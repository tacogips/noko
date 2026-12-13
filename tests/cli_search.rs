#![forbid(unsafe_code)]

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

fn app_root(home: &Path) -> std::path::PathBuf {
    home.join(".noko/nokoapp")
}

#[test]
fn search_status_read_only_on_fresh_root() {
    let home = tempfile::tempdir().unwrap();
    let status = json(home.path(), &["search", "status", "--output", "json"]);
    assert_eq!(status["initialized"], false);
    assert_eq!(status["document_count"], 0);
    assert!(!app_root(home.path()).join("search-index").exists());
    assert!(!app_root(home.path()).join("memory").exists());
    assert!(run(home.path(), &["search", "status"]).status.success());
}

#[test]
fn search_index_fresh_incremental_and_recovery() {
    let home = fixture();
    let args = ["search", "index", "--output", "json"];
    let first = json(home.path(), &args);
    assert_eq!(first["rebuilt"], true);
    assert_eq!(first["rebuild_reason"], "initialized");
    assert_eq!(first["documents_indexed"], 2);
    assert!(!app_root(home.path()).join("memory").exists());
    let second = json(home.path(), &args);
    assert_eq!(second["rebuilt"], false);
    assert!(second["rebuild_reason"].is_null());
    assert_eq!(second["documents_indexed"], 0);
    let index_dir = app_root(home.path()).join("search-index");
    let generation_dir = std::fs::read_dir(&index_dir)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .find(|path| {
            path.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("gen-")
        })
        .unwrap();
    std::fs::write(generation_dir.join("meta.json"), b"corrupt").unwrap();
    let recovered = json(home.path(), &args);
    assert_eq!(recovered["rebuilt"], true);
    assert_eq!(recovered["rebuild_reason"], "recovered");
}

#[test]
fn search_index_and_reindex_cover_local_memory() {
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore};
    let home = fixture();
    let root = app_root(&home.path().canonicalize().unwrap()).join("memory");
    std::fs::create_dir_all(&root).unwrap();
    let clock = noko_clock::SystemClock;
    let store = MemoryStore::new(&root, &clock);
    store
        .save(
            &MemoryId::new("local").unwrap(),
            &MemoryEntry {
                workflow_id: "workflow".into(),
                data: serde_json::json!({"text": "memory phrase"}),
            },
        )
        .unwrap();
    let first = json(home.path(), &["search", "index", "--output", "json"]);
    assert!(
        first["applied_sequences"]
            .as_object()
            .unwrap()
            .keys()
            .any(|key| key.starts_with("memory:"))
    );
    let status = json(home.path(), &["search", "status", "--output", "json"]);
    assert_eq!(status["documents_by_kind"]["memory"], 1);
    let rebuilt = json(home.path(), &["search", "reindex", "--output", "json"]);
    assert_eq!(rebuilt["rebuilt"], true);
    assert_eq!(rebuilt["rebuild_reason"], "explicit_reindex");
    assert!(rebuilt["generation"].as_u64().unwrap() > first["generation"].as_u64().unwrap());
    assert!(
        rebuilt["applied_sequences"]
            .as_object()
            .unwrap()
            .keys()
            .any(|key| key.starts_with("memory:"))
    );
    let status = json(home.path(), &["search", "status", "--output", "json"]);
    assert_eq!(status["documents_by_kind"]["memory"], 1);
}

#[test]
fn search_reindex_fresh_root_does_not_create_memory() {
    let home = tempfile::tempdir().unwrap();
    let result = json(home.path(), &["search", "reindex", "--output", "json"]);
    assert_eq!(result["rebuild_reason"], "explicit_reindex");
    assert!(!app_root(home.path()).join("memory").exists());
}

#[test]
fn search_reindex_unverified_enrollment_requires_flag() {
    let home = tempfile::tempdir().unwrap();
    json(home.path(), &["search", "index", "--output", "json"]);
    std::fs::write(
        app_root(home.path()).join("search-index/sync.sqlite"),
        b"corrupt",
    )
    .unwrap();
    json(home.path(), &["search", "index", "--output", "json"]);
    let status_args = ["search", "status", "--output", "json"];
    assert_eq!(
        json(home.path(), &status_args)["enrollment_unverified"],
        true
    );
    assert_eq!(
        run(home.path(), &["search", "reindex"]).status.code(),
        Some(1)
    );
    assert_eq!(
        json(home.path(), &status_args)["enrollment_unverified"],
        true
    );
    success(run(
        home.path(),
        &["search", "reindex", "--allow-omitted-sources"],
    ));
    assert_eq!(
        json(home.path(), &status_args)["enrollment_unverified"],
        false
    );
}

#[test]
fn search_query_independent_of_corrupt_memory() {
    let home = fixture();
    let memory = app_root(home.path()).join("memory");
    std::fs::create_dir_all(&memory).unwrap();
    std::fs::write(memory.join("bad.sqlite"), b"corrupt").unwrap();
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
    assert_eq!(result["results"].as_array().unwrap().len(), 1);
}

#[test]
fn search_double_dash_escapes_subcommand_words() {
    let home = tempfile::tempdir().unwrap();
    for word in ["index", "reindex", "status", "-flag"] {
        let result = json(home.path(), &["search", "--output", "json", "--", word]);
        assert!(result["results"].is_array(), "{word}: {result}");
    }
    assert!(
        run(home.path(), &["search", "--", "index", "--output", "json"])
            .status
            .success()
    );
    for args in [
        &["search", "index", "extra"][..],
        &["search", "status", "--allow-omitted-sources"][..],
    ] {
        assert_eq!(run(home.path(), args).status.code(), Some(2));
    }
}

#[test]
fn search_subcommands_help_and_skill() {
    let home = tempfile::tempdir().unwrap();
    for subcommand in ["index", "reindex", "status"] {
        assert!(
            run(home.path(), &["search", subcommand, "--help"])
                .status
                .success()
        );
    }
    assert!(
        run(home.path(), &["search", "index", "--skill"])
            .status
            .success()
    );
}
