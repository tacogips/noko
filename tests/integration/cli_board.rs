use std::{
    path::Path,
    process::{Command, Output},
};

fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", home.canonicalize().unwrap())
        .current_dir(home)
        .output()
        .unwrap()
}
fn fixture() -> (tempfile::TempDir, String) {
    let home = tempfile::tempdir().unwrap();
    let output = run(
        home.path(),
        &[
            "board", "create", "--topic", "general", "--title", "fixture",
        ],
    );
    assert!(output.status.success(), "{output:?}");
    let output = run(home.path(), &["board", "list", "--output", "json"]);
    assert!(output.status.success(), "{output:?}");
    let items: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let root = items["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["kind"] == "Topic")
        .unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned();
    (home, root)
}
fn create(home: &Path, parent: &str, title: &str) -> String {
    let output = run(
        home,
        &["board", "create", "--parent", parent, "--title", title],
    );
    assert!(output.status.success(), "{output:?}");
    String::from_utf8(output.stdout)
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .into()
}
#[test]
fn board_create_list_show_roundtrip() {
    let (home, _root) = fixture();
    let out = run(
        home.path(),
        &["board", "create", "--topic", "general", "--title", "alpha"],
    );
    assert!(out.status.success(), "{out:?}");
    let item = String::from_utf8(out.stdout)
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .to_owned();
    for args in [
        vec!["board", "list", "--topic", "general", "--output", "json"],
        vec!["board", "show", &item, "--output", "json"],
        vec!["board", "view", "topic:general", "--output", "json"],
    ] {
        let out = run(home.path(), &args);
        assert!(out.status.success(), "{out:?}");
        assert!(String::from_utf8_lossy(&out.stdout).contains(&item));
    }
    let text = run(home.path(), &["board", "show", &item]);
    let text = String::from_utf8(text.stdout).unwrap();
    assert!(text.contains("backlog") && text.contains("revision 0"));
    let text = run(home.path(), &["board", "view", "topic:general"]);
    let text = String::from_utf8(text.stdout).unwrap();
    assert!(
        text.lines()
            .any(|line| line.starts_with("backlog:") && line.contains(&item))
    );
    assert_eq!(text.lines().count(), noko_tasks::KanbanStatus::ORDER.len());
    let missing = run(home.path(), &["board", "show", "malformed"]);
    assert_eq!(missing.status.code(), Some(1));
    assert_eq!(String::from_utf8_lossy(&missing.stderr).lines().count(), 1);
}
#[test]
fn board_cycle_rejected_exit1() {
    let (h, root) = fixture();
    let a = create(h.path(), &root, "a");
    let b = create(h.path(), &a, "b");
    let out = run(h.path(), &["board", "move", &a, "--parent", &b]);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(String::from_utf8_lossy(&out.stderr).lines().count(), 1);
}
#[test]
fn board_location_cap_exit1() {
    let (h, root) = fixture();
    let item = create(h.path(), &root, "item");
    for n in 0..noko_tasks::MAX_ITEM_LOCATIONS {
        let parent = create(h.path(), &root, &format!("p{n}"));
        let out = run(h.path(), &["board", "locate", &item, "--parent", &parent]);
        assert_eq!(
            out.status.code(),
            Some(if n == noko_tasks::MAX_ITEM_LOCATIONS - 1 {
                1
            } else {
                0
            }),
            "{out:?}"
        );
    }
}
#[test]
fn board_status_stale_revision_exit1() {
    let (h, root) = fixture();
    let item = create(h.path(), &root, "item");
    assert!(
        run(
            h.path(),
            &["board", "status", &item, "todo", "--expected-revision", "0"]
        )
        .status
        .success()
    );
    let out = run(
        h.path(),
        &["board", "status", &item, "done", "--expected-revision", "0"],
    );
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(String::from_utf8_lossy(&out.stderr), "revision mismatch\n");
}
#[test]
fn board_comment_promote_once() {
    let (h, root) = fixture();
    let item = create(h.path(), &root, "item");
    let comment = run(h.path(), &["board", "comment", &item, "--body", "subtask"]);
    assert!(comment.status.success());
    let comment = String::from_utf8(comment.stdout).unwrap();
    let comment = comment.trim();
    assert!(
        run(h.path(), &["board", "promote", comment])
            .status
            .success()
    );
    let out = run(h.path(), &["board", "promote", comment]);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "comment already promoted\n"
    );
}
#[test]
fn board_view_lane_order_json() {
    let (h, root) = fixture();
    let out = run(h.path(), &["board", "view", &root, "--output", "json"]);
    assert!(out.status.success(), "{out:?}");
    let v: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    let statuses: Vec<_> = v["lanes"]
        .as_array()
        .unwrap()
        .iter()
        .map(|lane| lane["status"].as_str().unwrap())
        .collect();
    assert_eq!(
        statuses,
        [
            "proposed",
            "backlog",
            "todo",
            "in-progress",
            "waiting-user",
            "pending_review",
            "approved-for-merge",
            "verifying-integration",
            "blocked",
            "done",
            "cancelled"
        ]
    );
}
#[test]
fn board_help_lists_subcommands() {
    let h = tempfile::tempdir().unwrap();
    let out = run(h.path(), &["board", "--help"]);
    assert!(out.status.success());
    let text = String::from_utf8(out.stdout).unwrap();
    for name in [
        "list", "show", "create", "move", "locate", "unlocate", "status", "comment", "promote",
        "link", "view",
    ] {
        assert!(text.contains(name));
    }
}
#[test]
fn board_unknown_subcommand_usage() {
    let h = tempfile::tempdir().unwrap();
    assert_eq!(run(h.path(), &["board", "unknown"]).status.code(), Some(2));
}

#[test]
fn board_status_output_roundtrips_and_accepts_pascal_case() {
    let (h, root) = fixture();
    let item = create(h.path(), &root, "item");
    let out = run(
        h.path(),
        &[
            "board",
            "status",
            &item,
            "InProgress",
            "--expected-revision",
            "0",
        ],
    );
    assert!(out.status.success(), "{out:?}");
    let out = run(h.path(), &["board", "show", &item, "--output", "json"]);
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    let status = value["status"].as_str().unwrap();
    assert_eq!(status, "in-progress");
    let out = run(
        h.path(),
        &["board", "status", &item, status, "--expected-revision", "1"],
    );
    assert!(out.status.success(), "{out:?}");
}

#[test]
fn reads_do_not_create_topic_anchor() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec!["board", "list", "--topic", "general"],
        vec!["board", "view", "topic:general"],
    ] {
        let out = run(home.path(), &args);
        assert_eq!(out.status.code(), Some(1));
        assert_eq!(String::from_utf8_lossy(&out.stderr), "item not found\n");
    }
    let count = || {
        let out = run(home.path(), &["board", "list", "--output", "json"]);
        assert!(out.status.success());
        let items: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
        items["items"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|item| item["kind"] == "Topic")
            .count()
    };
    assert_eq!(count(), 0);
    for _ in 0..2 {
        let out = run(
            home.path(),
            &[
                "board", "create", "--topic", "general", "--title", "example",
            ],
        );
        assert!(out.status.success(), "{out:?}");
        assert_eq!(count(), 1);
    }
}

#[test]
fn existing_topic_without_anchor_reports_how_to_create_it() {
    let home = tempfile::tempdir().unwrap();
    let initialized = run(home.path(), &["topic", "list"]);
    assert!(initialized.status.success(), "{initialized:?}");
    for args in [
        vec!["board", "list", "--topic", "general"],
        vec!["board", "view", "topic:general"],
    ] {
        let output = run(home.path(), &args);
        assert_eq!(output.status.code(), Some(1), "{output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr)
                .contains("topic has no board anchor yet; create it with board create --topic"),
            "{output:?}"
        );
    }
}
