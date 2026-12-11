use std::{fs, process::Command};

#[test]
fn workflow_versions_paging_and_usage() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let source = root.join("source");
    fs::create_dir(&source).unwrap();
    let definition = source.join("workflow.json");
    fs::write(&definition, r#"{"id":"fixture","nodes":[]}"#).unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .current_dir(&root)
            .output()
            .unwrap()
    };
    let ok = |args: &[&str]| {
        let out = run(args);
        assert!(
            out.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        out
    };
    ok(&[
        "workflow",
        "register",
        source.to_str().unwrap(),
        "--mutable",
    ]);
    for description in ["one", "two"] {
        fs::write(
            &definition,
            format!(r#"{{"id":"fixture","description":"{description}","nodes":[]}}"#),
        )
        .unwrap();
        ok(&["workflow", "update", "fixture", source.to_str().unwrap()]);
    }
    let out = ok(&["workflow", "versions", "fixture", "--output", "json"]);
    let json: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    let snapshots = json["snapshots"].as_array().unwrap();
    assert!(snapshots.len() >= 3);
    let cursor = snapshots[0]["snapshotId"].as_str().unwrap();
    let out = ok(&[
        "workflow",
        "versions",
        "fixture",
        "--before-snapshot",
        cursor,
        "--limit",
        "1",
        "--output",
        "json",
    ]);
    let json: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    let page = json["snapshots"].as_array().unwrap();
    assert_eq!(page.len(), 1);
    assert_eq!(page[0]["snapshotId"], snapshots[1]["snapshotId"]);
    let out = ok(&[
        "workflow",
        "versions",
        "fixture",
        "--before-snapshot",
        cursor,
        "--limit",
        "1",
        "--output",
        "text",
    ]);
    let text_page: Vec<serde_json::Value> = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(&text_page, page);
    let oldest = snapshots.last().unwrap()["snapshotId"].as_str().unwrap();
    let out = ok(&[
        "workflow",
        "versions",
        "fixture",
        "--before-snapshot",
        oldest,
        "--output",
        "json",
    ]);
    let json: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert!(json["snapshots"].as_array().unwrap().is_empty());
    let out = ok(&[
        "workflow", "versions", "fixture", "--limit", "1000", "--output", "json",
    ]);
    let json: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    let all = json["snapshots"].as_array().unwrap();
    assert_eq!(all, snapshots);
    let out = run(&[
        "workflow",
        "versions",
        "fixture",
        "--before-snapshot",
        "missing",
    ]);
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("SNAPSHOT_NOT_FOUND"));
    for cursor in ["../bad", ""] {
        let out = run(&[
            "workflow",
            "versions",
            "fixture",
            "--before-snapshot",
            cursor,
        ]);
        assert_eq!(out.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&out.stderr).contains("invalid snapshot cursor"));
    }
    for args in [
        vec!["--limit", "0"],
        vec!["--limit", "1001"],
        vec!["--limit", "bad"],
        vec!["--output", "bad"],
    ] {
        let mut command = vec!["workflow", "versions", "fixture"];
        command.extend(args);
        assert_eq!(run(&command).status.code(), Some(2), "{command:?}");
    }
    for n in 0..50 {
        fs::write(
            &definition,
            format!(r#"{{"id":"fixture","description":"extra-{n}","nodes":[]}}"#),
        )
        .unwrap();
        ok(&["workflow", "update", "fixture", source.to_str().unwrap()]);
    }
    let out = ok(&["workflow", "versions", "fixture", "--output", "json"]);
    let json: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    let default_page = json["snapshots"].as_array().unwrap();
    let out = ok(&[
        "workflow", "versions", "fixture", "--limit", "1000", "--output", "json",
    ]);
    let json: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    let all = json["snapshots"].as_array().unwrap();
    assert!(all.len() > 100);
    assert_eq!(default_page.len(), 100);
    assert_eq!(default_page.as_slice(), &all[..100]);
}
