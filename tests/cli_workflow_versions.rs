#![forbid(unsafe_code)]
#[path = "common/config_db.rs"]
mod config_db;

use config_db::IsolatedNokoEnv;
use std::fs;

#[test]
fn workflow_versions_paging_and_usage() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let source = root.join("source");
    fs::create_dir(&source).unwrap();
    let definition = source.join("workflow.json");
    let document = |description: &str| {
        serde_json::json!({
        "id": "fixture", "description": description,
        "nodes": [{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],
        "steps": [{"id":"run","nodeId":"run"}]
    }).to_string()
    };
    fs::write(&definition, document("initial")).unwrap();
    let run = |args: &[&str]| env.command().args(args).output().unwrap();
    let ok = |args: &[&str]| {
        let out = run(args);
        assert!(
            out.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        out
    };
    ok(&["workflow", "register", source.to_str().unwrap()]);
    for description in ["one", "two"] {
        fs::write(&definition, document(description)).unwrap();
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
    for n in 0..101 {
        fs::write(&definition, document(&format!("extra-{n}"))).unwrap();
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
