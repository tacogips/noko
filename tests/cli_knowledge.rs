use noko_knowledge::{ChatLogArchive, KnowledgeStore, SqliteKnowledgeStore};
use noko_tasks::{
    SqliteTaskStore, TaskStore, TopicConfig, TopicId, TopicKind, TopicSandboxCeiling,
};
use std::{
    path::Path,
    process::{Command, Output, Stdio},
    sync::Arc,
};

const SECRET: &str = "sk-test-synthetic-secret-for-redaction-123456";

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
    home
}

fn file(home: &Path, name: &str, contents: &str) -> String {
    let path = home.join(name);
    std::fs::write(&path, contents).unwrap();
    path.to_string_lossy().into_owned()
}

fn add(home: &Path, name: &str, body: &str, topic: &str) -> String {
    let path = file(home, name, body);
    let output = success(run(
        home,
        &[
            "knowledge",
            "add",
            "--library",
            "lib",
            "--notebook",
            "book",
            "--file",
            &path,
            "--topic",
            topic,
        ],
    ));
    output.split_whitespace().next().unwrap().to_owned()
}

fn knowledge_store(home: &Path) -> SqliteKnowledgeStore {
    let dir = home.canonicalize().unwrap().join(".noko/nokoapp/knowledge");
    let root = noko_fsafe::Root::open(&dir, true, None).unwrap();
    SqliteKnowledgeStore::open(
        dir.join("knowledge.sqlite"),
        root,
        noko_redact::Redactor::new(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap()
}

#[test]
fn knowledge_add_title_from_heading() {
    let home = fixture();
    let id = add(
        home.path(),
        "note.md",
        "Intro\n# Named Heading\nBody",
        "general",
    );
    let output = success(run(
        home.path(),
        &["knowledge", "show", &id, "--output", "json"],
    ));
    let note: serde_json::Value = serde_json::from_str(&output).unwrap();
    assert_eq!(note["title"], "Named Heading");
}

#[test]
fn knowledge_update_stale_revision_exit1() {
    let home = fixture();
    let id = add(home.path(), "note.md", "# Original", "general");
    let path = file(home.path(), "update.md", "# Updated");
    success(run(
        home.path(),
        &[
            "knowledge",
            "update",
            &id,
            "--file",
            &path,
            "--expected-revision",
            "1",
        ],
    ));
    let stale = run(
        home.path(),
        &[
            "knowledge",
            "update",
            &id,
            "--file",
            &path,
            "--expected-revision",
            "1",
        ],
    );
    assert_eq!(stale.status.code(), Some(1), "{stale:?}");
}

#[test]
fn knowledge_chat_log_not_writable_via_cli() {
    let home = fixture();
    let store = knowledge_store(home.path());
    let id = store
        .archive_chat_log(ChatLogArchive {
            library: "lib".into(),
            notebook: "book".into(),
            thread_ref: "thread-one".into(),
            topic: Some("topic:general".into()),
            transcript: vec!["hello".into()],
            linked_artifact_refs: vec![],
        })
        .unwrap();
    let revision = store.get_note(id).unwrap().unwrap().revision.to_string();
    drop(store);
    let path = file(home.path(), "update.md", "# Altered");
    let output = run(
        home.path(),
        &[
            "knowledge",
            "update",
            &id.0.to_string(),
            "--file",
            &path,
            "--expected-revision",
            &revision,
        ],
    );
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    assert!(
        knowledge_store(home.path())
            .get_note(id)
            .unwrap()
            .unwrap()
            .read_only
    );
}

#[test]
fn knowledge_attach_dedup() {
    let home = fixture();
    let id = add(home.path(), "note.md", "# Attachment", "general");
    let path = file(home.path(), "data.txt", "attachment bytes");
    let first = success(run(
        home.path(),
        &[
            "knowledge",
            "attach",
            &id,
            "--file",
            &path,
            "--media-type",
            "text/plain",
        ],
    ));
    let second = success(run(
        home.path(),
        &[
            "knowledge",
            "attach",
            &id,
            "--file",
            &path,
            "--media-type",
            "text/plain",
        ],
    ));
    assert_eq!(first, second);
    let attachments = home.path().join(".noko/nokoapp/knowledge/attachments");
    assert_eq!(std::fs::read_dir(attachments).unwrap().count(), 1);
}

#[test]
fn knowledge_search_scoped_to_topic() {
    let home = fixture();
    let home_path = home.path().canonicalize().unwrap();
    std::fs::create_dir_all(home_path.join(".noko/nokoapp/tasks")).unwrap();
    let tasks = SqliteTaskStore::open(
        &home_path.join(".noko/nokoapp/tasks/tasks.sqlite"),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    for slug in ["general", "other"] {
        let id = TopicId::new(format!("topic:{slug}")).unwrap();
        if tasks.get_topic(&id).unwrap().is_none() {
            tasks
                .create_topic(TopicConfig {
                    id,
                    kind: TopicKind::General,
                    memory_id: format!("topic-{slug}"),
                    delegatable_tags: vec![],
                    allow_delegate_nodes: None,
                    sandbox_ceiling: TopicSandboxCeiling::default(),
                    preferred_workflows: vec![],
                    autonomous_pool: None,
                })
                .unwrap();
        }
    }
    drop(tasks);
    let wanted = add(home.path(), "one.md", "# First\nquartzneedle", "general");
    let excluded = add(home.path(), "two.md", "# Second\nquartzneedle", "other");
    let result = success(run(
        home.path(),
        &[
            "knowledge",
            "search",
            "quartzneedle",
            "--topic",
            "general",
            "--output",
            "json",
        ],
    ));
    let value: serde_json::Value = serde_json::from_str(&result).unwrap();
    let results = value["results"].as_array().unwrap();
    assert!(
        results
            .iter()
            .any(|hit| hit["id"].as_str().is_some_and(|id| id.contains(&wanted))),
        "{result}"
    );
    assert!(
        !results
            .iter()
            .any(|hit| hit["id"].as_str().is_some_and(|id| id.contains(&excluded))),
        "{result}"
    );
}

#[test]
fn knowledge_body_redacted() {
    let home = fixture();
    let id = add(
        home.path(),
        "secret.md",
        &format!("# Secret\n{SECRET}"),
        "general",
    );
    for format in ["text", "json"] {
        let result = success(run(
            home.path(),
            &["knowledge", "show", &id, "--output", format],
        ));
        assert!(!result.contains(SECRET));
        assert!(result.contains("[REDACTED]"));
    }
}

#[cfg(unix)]
#[test]
fn knowledge_file_symlink_rejected() {
    let home = fixture();
    let target = file(home.path(), "target.md", "# Target");
    let link = home.path().join("link.md");
    std::os::unix::fs::symlink(&target, &link).unwrap();
    let output = run(
        home.path(),
        &[
            "knowledge",
            "add",
            "--library",
            "lib",
            "--notebook",
            "book",
            "--file",
            link.to_str().unwrap(),
        ],
    );
    assert_eq!(output.status.code(), Some(1), "{output:?}");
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
            &target,
        ],
    ));
}

#[test]
fn knowledge_stdin_add_and_update() {
    let home = fixture();
    let input = file(home.path(), "stdin.md", "# From stdin\ninitial body");
    let invoke = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", home.path().canonicalize().unwrap())
            .current_dir(home.path())
            .stdin(Stdio::from(std::fs::File::open(&input).unwrap()))
            .output()
            .unwrap()
    };
    let output = success(invoke(&[
        "knowledge",
        "add",
        "--library",
        "lib",
        "--notebook",
        "book",
        "--stdin",
    ]));
    let id = output.split_whitespace().next().unwrap();
    std::fs::write(&input, "# Updated stdin\nnew body").unwrap();
    success(invoke(&[
        "knowledge",
        "update",
        id,
        "--stdin",
        "--expected-revision",
        "1",
    ]));
    let shown = success(run(home.path(), &["knowledge", "show", id]));
    assert!(shown.contains("new body"), "{shown}");
}

#[test]
fn knowledge_rejects_input_above_16_mib() {
    let home = fixture();
    let input = home.path().join("oversized.md");
    std::fs::File::create(&input)
        .unwrap()
        .set_len(16 * 1024 * 1024 + 1)
        .unwrap();
    let input_path = input.to_str().unwrap();
    let file_output = run(
        home.path(),
        &[
            "knowledge",
            "add",
            "--library",
            "lib",
            "--notebook",
            "book",
            "--file",
            input_path,
        ],
    );
    assert_eq!(file_output.status.code(), Some(1), "{file_output:?}");
    assert!(String::from_utf8_lossy(&file_output.stderr).contains("file exceeds size limit"));
    let stdin_output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args([
            "knowledge",
            "add",
            "--library",
            "lib",
            "--notebook",
            "book",
            "--stdin",
        ])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(home.path())
        .stdin(Stdio::from(std::fs::File::open(input).unwrap()))
        .output()
        .unwrap();
    assert_eq!(stdin_output.status.code(), Some(1), "{stdin_output:?}");
    assert!(String::from_utf8_lossy(&stdin_output.stderr).contains("input too large"));
}

#[test]
fn knowledge_list_category_filters() {
    let home = fixture();
    let note_id = add(home.path(), "note.md", "# Knowledge", "general");
    let store = knowledge_store(home.path());
    let chat_id = store
        .archive_chat_log(ChatLogArchive {
            library: "lib".into(),
            notebook: "book".into(),
            thread_ref: "thread-one".into(),
            topic: Some("topic:general".into()),
            transcript: vec!["hello".into()],
            linked_artifact_refs: vec![],
        })
        .unwrap()
        .0
        .to_string();
    drop(store);
    for (category, included, excluded) in [
        ("knowledge", &note_id, &chat_id),
        ("chat-log", &chat_id, &note_id),
    ] {
        let output = success(run(
            home.path(),
            &[
                "knowledge",
                "list",
                "--category",
                category,
                "--output",
                "json",
            ],
        ));
        assert!(output.contains(included), "{output}");
        assert!(!output.contains(excluded), "{output}");
        let envelope: serde_json::Value = serde_json::from_str(&output).unwrap();
        assert!(
            envelope["notes"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row.to_string().contains(included))
        );
    }
}

#[test]
fn knowledge_link_persists_direction() {
    let home = fixture();
    let src = add(home.path(), "one.md", "# Source", "general");
    let dst = add(home.path(), "two.md", "# Destination", "general");
    success(run(home.path(), &["knowledge", "link", &src, &dst]));
    let src_id = serde_json::from_value(serde_json::Value::String(src)).unwrap();
    let dst_id = serde_json::from_value(serde_json::Value::String(dst)).unwrap();
    let links = knowledge_store(home.path())
        .list_note_links(src_id)
        .unwrap();
    assert_eq!(links.len(), 1);
    assert_eq!(links[0].dst, dst_id);
    assert_eq!(links[0].kind, "link");
}

#[test]
fn knowledge_invalid_arguments_exit_with_usage_error() {
    let home = fixture();
    for args in [
        vec!["knowledge", "add", "--library", "lib", "--notebook", "book"],
        vec!["knowledge", "list", "--category", "invalid"],
        vec!["knowledge", "link", "only-one-id"],
        vec![
            "knowledge",
            "update",
            "id",
            "--stdin",
            "--expected-revision",
            "bad",
        ],
    ] {
        let output = run(home.path(), &args);
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
    }
}

#[test]
fn knowledge_search_finds_topicless_note() {
    let home = fixture();
    let path = file(
        home.path(),
        "topicless.md",
        "# Topicless\ntopiclessquartzneedle",
    );
    let added = success(run(
        home.path(),
        &[
            "knowledge",
            "add",
            "--library",
            "lib",
            "--notebook",
            "book",
            "--file",
            &path,
        ],
    ));
    let id = added.split_whitespace().next().unwrap();
    let result = success(run(
        home.path(),
        &[
            "knowledge",
            "search",
            "topiclessquartzneedle",
            "--output",
            "json",
        ],
    ));
    assert!(result.contains(id), "{result}");
}

#[test]
fn knowledge_rejects_chat_log_tags() {
    let home = fixture();
    let input = home.path().join("note.md");
    std::fs::write(&input, "# note").unwrap();
    let output = run(
        home.path(),
        &[
            "knowledge",
            "add",
            "--library",
            "lib",
            "--notebook",
            "book",
            "--file",
            input.to_str().unwrap(),
            "--tag",
            "chat-log:reserved",
        ],
    );
    assert_eq!(output.status.code(), Some(2), "{output:?}");
}
