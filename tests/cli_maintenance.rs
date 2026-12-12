#![forbid(unsafe_code)]
#[path = "common/config_db.rs"]
mod config_db;

use config_db::IsolatedNokoEnv;
use std::{
    collections::BTreeSet,
    path::Path,
    process::{Command, Output},
};

use noko::cli::inventory::cli_inventory;
use noko_clock::SystemClock;
use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore, records::RecordInput};
use tempfile::TempDir;

fn run(home: &Path, args: &[&str]) -> Output {
    let home = home.canonicalize().unwrap();
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", &home)
        .env("XDG_CONFIG_HOME", home.join(".config"))
        .env("NOKO_STATE_DIR", home.join("state"))
        .current_dir(&home)
        .output()
        .expect("run noko")
}

fn make_old(path: &Path) {
    let file = std::fs::File::open(path).unwrap();
    file.set_times(std::fs::FileTimes::new().set_modified(std::time::UNIX_EPOCH))
        .unwrap();
}

fn success(output: &Output) {
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn check_catalog(group: &str, expected: &[&str]) {
    let home = TempDir::new().unwrap();
    let prefix = format!("noko {group} ");
    let entries: Vec<_> = cli_inventory()
        .into_iter()
        .filter(|(path, _)| path.starts_with(&prefix))
        .collect();
    let actual: BTreeSet<_> = entries
        .iter()
        .map(|(path, _)| path.strip_prefix(&prefix).unwrap())
        .collect();
    assert_eq!(actual, expected.iter().copied().collect());
    for (path, options) in entries {
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        args.push("--help");
        let output = run(home.path(), &args);
        success(&output);
        assert!(output.stderr.is_empty(), "{path}: help must be on stdout");
        let help = String::from_utf8(output.stdout).unwrap();
        for option in options {
            assert!(help.contains(option), "{path} missing {option} in {help}");
        }
    }
}

#[test]
fn memory_paths_match_catalog() {
    check_catalog(
        "memory",
        &[
            "save",
            "update",
            "load",
            "search",
            "metadata",
            "tags",
            "related-ids",
            "history",
            "show-version",
            "restore-version",
            "retire-history",
            "undo",
            "redo",
        ],
    );
    memory_catalog_operations_execute();
}

#[test]
fn cache_paths_match_catalog() {
    check_catalog(
        "cache",
        &[
            "configure",
            "put",
            "get",
            "keys",
            "protect",
            "reconcile",
            "maintain",
            "delete",
            "prune",
        ],
    );
    cache_catalog_operations_execute();
}

#[test]
fn doctor_reports_legacy_dir_without_reading() {
    let home = TempDir::new().unwrap();
    let legacy = home.path().join(".riela");
    std::fs::create_dir(&legacy).unwrap();
    let secret = legacy.join("private-data");
    std::fs::write(&secret, "must-not-appear-in-report").unwrap();
    for args in [
        &["doctor", "--output", "json"][..],
        &["doctor", "storage", "--output", "json"][..],
    ] {
        let output = run(home.path(), args);
        success(&output);
        let report = String::from_utf8(output.stdout).unwrap();
        let json: serde_json::Value = serde_json::from_str(&report).unwrap();
        assert_eq!(json["legacy_riela_present"], true, "{report}");
        assert!(!report.contains("must-not-appear-in-report"));
        assert_eq!(
            std::fs::read(&secret).unwrap(),
            b"must-not-appear-in-report"
        );
    }
}

#[test]
fn doctor_storage_honors_scope_and_top() {
    let home = TempDir::new().unwrap();
    let project = home.path().join("project");
    std::fs::create_dir_all(project.join(".noko/small")).unwrap();
    std::fs::create_dir_all(project.join(".noko/large")).unwrap();
    std::fs::write(project.join(".noko/small/file"), [0_u8; 3]).unwrap();
    std::fs::write(project.join(".noko/large/file"), [0_u8; 20]).unwrap();
    let output = run(
        home.path(),
        &[
            "doctor",
            "storage",
            "--scope",
            "project",
            "--working-dir",
            project.to_str().unwrap(),
            "--top",
            "1",
            "--output",
            "json",
        ],
    );
    success(&output);
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["storage"]["bytes"], 23);
    let stores = report["storage"]["stores"].as_array().unwrap();
    assert_eq!(stores.len(), 1);
    assert_eq!(stores[0]["bytes"], 20);
}

#[cfg(unix)]
#[test]
fn gc_never_follows_symlink() {
    use std::os::unix::fs::symlink;
    let home = TempDir::new().unwrap();
    let outside = TempDir::new().unwrap();
    let marker = outside.path().join("marker");
    std::fs::write(&marker, "preserve").unwrap();
    make_old(&marker);
    let receipts = home.path().join(".noko/nokoapp/events/receipts");
    std::fs::create_dir_all(&receipts).unwrap();
    symlink(outside.path(), receipts.join("linked")).unwrap();
    assert!(
        Command::new("touch")
            .args(["-h", "-t", "197001010000"])
            .arg(receipts.join("linked"))
            .status()
            .unwrap()
            .success()
    );
    let output = run(home.path(), &["gc", "--scope", "user"]);
    success(&output);
    assert_eq!(std::fs::read(marker).unwrap(), b"preserve");
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(
        report["skipped"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v.as_str().is_some_and(|s| s.ends_with("linked")))
    );
    assert!(
        std::fs::symlink_metadata(receipts.join("linked"))
            .unwrap()
            .file_type()
            .is_symlink()
    );
}

#[test]
fn gc_dry_run_deletes_nothing() {
    let home = TempDir::new().unwrap();
    let receipts = home.path().join(".noko/nokoapp/events/receipts");
    std::fs::create_dir_all(&receipts).unwrap();
    let marker = receipts.join("receipt");
    std::fs::write(&marker, "preserve").unwrap();
    make_old(&marker);
    let output = run(home.path(), &["gc", "--scope", "user", "--dry-run"]);
    success(&output);
    assert_eq!(std::fs::read(marker).unwrap(), b"preserve");
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(
        report["would_delete"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v.as_str().is_some_and(|s| s.ends_with("receipt")))
    );
}

#[test]
fn storage_compact_roundtrip() {
    let home = TempDir::new().unwrap();
    let root = home.path().join("memory");
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let clock = SystemClock;
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("example").unwrap();
    let entry = MemoryEntry {
        workflow_id: "workflow".into(),
        data: serde_json::json!({"message": "preserved"}),
    };
    store.save(&id, &entry).unwrap();
    let root_arg = root.to_str().unwrap();
    let input = |payload| RecordInput {
        node_id: None,
        tags: vec![],
        related_record_ids: vec![],
        files: None,
        payload,
    };
    let record = store
        .save_record(
            &id,
            "workflow",
            &input(serde_json::json!("x".repeat(500_000))),
        )
        .unwrap();
    store
        .update_record(
            &id,
            "workflow",
            None,
            record.record_id,
            &input(serde_json::json!("small")),
        )
        .unwrap();
    store
        .retire_through(&id, record.record_id, 1, 2, false)
        .unwrap();
    let db = root.join("example.sqlite");
    let before = std::fs::metadata(&db).unwrap();
    let output = run(
        home.path(),
        &["storage", "compact", "--memory-root", root_arg],
    );
    success(&output);
    let plan: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(plan["applied"], false);
    assert!(
        plan["stores"]
            .as_array()
            .unwrap()
            .iter()
            .any(|s| s["reclaimable_bytes"].as_u64().unwrap() > 0)
    );
    let repeated = run(
        home.path(),
        &["storage", "compact", "--memory-root", root_arg],
    );
    success(&repeated);
    let repeated: serde_json::Value = serde_json::from_slice(&repeated.stdout).unwrap();
    assert_eq!(
        plan["stores"][0]["freelist_count"],
        repeated["stores"][0]["freelist_count"]
    );
    let after_plan = std::fs::metadata(&db).unwrap();
    assert_eq!(before.len(), after_plan.len());
    assert_eq!(before.modified().unwrap(), after_plan.modified().unwrap());
    let output = run(
        home.path(),
        &["storage", "compact", "--apply", "--memory-root", root_arg],
    );
    success(&output);
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["applied"], true);
    let sizes = &result["stores"][0];
    assert!(sizes["bytes_after"].as_u64().unwrap() < sizes["bytes_before"].as_u64().unwrap());
    assert!(store.load_all_workflows(&id).unwrap().contains(&entry));
}

fn memory_catalog_operations_execute() {
    let home = TempDir::new().unwrap();
    let invoke = |args: &[&str]| {
        let output = run(home.path(), args);
        success(&output);
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()
    };
    let saved = invoke(&[
        "memory",
        "save",
        "m",
        "--workflow-id",
        "w",
        "--payload-json",
        "{\"value\":1}",
        "--tag",
        "one",
    ]);
    let id = saved["recordId"].as_i64().unwrap().to_string();
    for operation in ["load", "search", "tags", "related-ids"] {
        let value = invoke(&[
            "memory",
            operation,
            "m",
            "--workflow-id",
            "w",
            "--record-id",
            &id,
        ]);
        let key = match operation {
            "tags" => "tags",
            "related-ids" => "relatedIds",
            _ => "records",
        };
        assert!(value[key].is_array());
    }
    invoke(&[
        "memory",
        "update",
        "m",
        "--workflow-id",
        "w",
        "--record-id",
        &id,
        "--payload-json",
        "{\"value\":2}",
    ]);
    let history = invoke(&["memory", "history", "m", "--record-id", &id]);
    assert_eq!(history["versions"].as_array().unwrap().len(), 2);
    let shown = invoke(&[
        "memory",
        "show-version",
        "m",
        "--record-id",
        &id,
        "--version",
        "1",
    ]);
    assert_eq!(shown["record"]["payload"]["value"], 1);
    let undone = invoke(&[
        "memory",
        "undo",
        "m",
        "--record-id",
        &id,
        "--expected-head-version",
        "2",
    ]);
    assert_eq!(undone["record"]["payload"]["value"], 1);
    invoke(&[
        "memory",
        "redo",
        "m",
        "--record-id",
        &id,
        "--expected-head-version",
        "1",
    ]);
    invoke(&[
        "memory",
        "restore-version",
        "m",
        "--record-id",
        &id,
        "--version",
        "1",
        "--expected-head-version",
        "2",
    ]);
    let metadata = invoke(&[
        "memory",
        "metadata",
        "m",
        "--memory-root",
        home.path().to_str().unwrap(),
    ]);
    assert_eq!(metadata["memoryId"], "m");
    assert_eq!(
        metadata["databasePath"],
        home.path().join("m.sqlite").to_str().unwrap()
    );
    let rejected = run(
        home.path(),
        &[
            "memory",
            "retire-history",
            "m",
            "--record-id",
            &id,
            "--through-version",
            "1",
            "--expected-head-version",
            "3",
        ],
    );
    assert_eq!(rejected.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&rejected.stderr).contains("explicit absolute --memory-root"));
    let scoped = [
        "memory",
        "retire-history",
        "m",
        "--memory-root",
        "relative",
        "--record-id",
        &id,
        "--workflow-id",
        "w",
        "--node-id",
        "n",
        "--tag",
        "one",
        "--through-version",
        "1",
        "--expected-head-version",
        "3",
    ];
    let relative = run(home.path(), &scoped);
    assert_eq!(relative.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&relative.stderr).contains("explicit absolute --memory-root"));
    let history_before = invoke(&["memory", "history", "m", "--record-id", &id]);
    assert_eq!(history_before["versions"].as_array().unwrap().len(), 3);
    let history_after = invoke(&["memory", "history", "m", "--record-id", &id]);
    assert_eq!(history_after, history_before);
}

#[test]
fn memory_retirement_enforces_complete_scope_atomically() {
    let home = TempDir::new().unwrap();
    let root = home
        .path()
        .canonicalize()
        .unwrap()
        .join(".noko/nokoapp/memory");
    let root = root.to_str().unwrap();
    let call = |args: &[&str]| run(home.path(), args);
    let saved = call(&[
        "memory",
        "save",
        "m",
        "--workflow-id",
        "w",
        "--node-id",
        "n",
        "--tag",
        "one",
        "--payload-json",
        "1",
    ]);
    success(&saved);
    let saved: serde_json::Value = serde_json::from_slice(&saved.stdout).unwrap();
    let id = saved["recordId"].as_i64().unwrap().to_string();
    success(&call(&[
        "memory",
        "update",
        "m",
        "--workflow-id",
        "w",
        "--record-id",
        &id,
        "--tag",
        "one",
        "--payload-json",
        "2",
    ]));
    let args = [
        "memory",
        "retire-history",
        "m",
        "--memory-root",
        root,
        "--record-id",
        &id,
        "--workflow-id",
        "w",
        "--node-id",
        "n",
        "--tag",
        "one",
        "--expected-head-version",
        "2",
        "--through-version",
        "1",
    ];
    let mut mismatch = args;
    mismatch[11] = "other";
    assert!(!call(&mismatch).status.success());
    let history = || {
        let output = call(&["memory", "history", "m", "--record-id", &id]);
        success(&output);
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()
    };
    assert_eq!(history()["versions"].as_array().unwrap().len(), 2);
    let mut preview = args.to_vec();
    preview.push("--dry-run");
    success(&call(&preview));
    assert_eq!(history()["versions"].as_array().unwrap().len(), 2);
    success(&call(&args));
    assert_eq!(history()["versions"].as_array().unwrap().len(), 1);
}

#[test]
fn cache_keys_initializes_an_empty_store() {
    let home = TempDir::new().unwrap();
    let cache_root = home.path().join("cache-root");
    let output = run(
        home.path(),
        &[
            "cache",
            "keys",
            "new",
            "--scope",
            "scope",
            "--cache-root",
            cache_root.to_str().unwrap(),
        ],
    );
    success(&output);
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap(),
        serde_json::json!([])
    );
    assert!(cache_root.join("new.cache.sqlite").is_file());
}

fn cache_catalog_operations_execute() {
    let home = TempDir::new().unwrap();
    let invoke = |args: &[&str]| {
        let output = run(home.path(), args);
        success(&output);
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()
    };
    let payload = home.path().join("payload.json");
    let ids = home.path().join("ids.json");
    let references = home.path().join("references.json");
    std::fs::write(&payload, "{\"value\":1}").unwrap();
    std::fs::write(&ids, "[\"c\"]").unwrap();
    std::fs::write(&references, "[]").unwrap();
    let payload = payload.to_str().unwrap();
    let ids = ids.to_str().unwrap();
    let references = references.to_str().unwrap();
    let configured = invoke(&["cache", "configure", "c"]);
    assert_eq!(configured["deletedCount"], 0);
    assert_eq!(configured["results"], serde_json::json!([]));
    assert_eq!(configured["stats"]["entryCount"], 0);
    let timestamp = chrono::Utc::now().to_rfc3339();
    invoke(&[
        "cache",
        "put",
        "c",
        "--scope",
        "s",
        "--key",
        "k",
        "--fetched-at",
        &timestamp,
        "--payload-file",
        payload,
    ]);
    let got = invoke(&["cache", "get", "c", "--scope", "s", "--key", "k"]);
    let revision = got["results"][0]["entry"]["revision"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(got["results"][0]["entry"]["payload"]["value"], 1);
    assert_eq!(
        invoke(&["cache", "keys", "c", "--scope", "s"]),
        serde_json::json!(["k"])
    );
    invoke(&[
        "cache",
        "protect",
        "c",
        "--scope",
        "s",
        "--key",
        "k",
        "--expected-revision",
        &revision,
    ]);
    invoke(&[
        "cache",
        "reconcile",
        "c",
        "--scope",
        "s",
        "--references-file",
        references,
    ]);
    invoke(&["cache", "maintain", "--cache-ids-file", ids]);
    let deleted = invoke(&[
        "cache",
        "delete",
        "c",
        "--scope",
        "s",
        "--key",
        "k",
        "--expected-revision",
        &revision,
    ]);
    assert_eq!(deleted["deletedCount"], 1);
    let pruned = invoke(&["cache", "prune", "c"]);
    assert_eq!(pruned["deletedCount"], 0);
    assert_eq!(pruned["results"], serde_json::json!([]));
    assert_eq!(pruned["stats"]["entryCount"], 0);
}

#[test]
fn maintenance_errors_and_group_help() {
    let home = TempDir::new().unwrap();
    for group in ["memory", "cache", "storage"] {
        let output = run(home.path(), &[group, "--help"]);
        success(&output);
        assert!(!output.stdout.is_empty());
        let output = run(home.path(), &[group]);
        success(&output);
        assert!(!output.stdout.is_empty());
    }
    for args in [
        &["gc", "--dry-run=false"][..],
        &["storage", "compact", "--apply=true"][..],
        &["storage", "compact", "--max-batch", "1"][..],
        &["cache", "configure", "c", "--ttl-seconds", "0"][..],
    ] {
        assert_eq!(run(home.path(), args).status.code(), Some(2));
    }
    for args in [
        &["storage", "container", "--keep-storage-mib", "1"][..],
        &[
            "storage",
            "container",
            "--reclaim",
            "--keep-storage-mib",
            "0",
        ][..],
        &[
            "storage",
            "container",
            "--reclaim",
            "--keep-storage-mib",
            "10485761",
        ][..],
        &["storage", "container", "--output", "xml"][..],
    ] {
        assert_eq!(run(home.path(), args).status.code(), Some(2));
    }
    let output = run(home.path(), &["storage", "container"]);
    success(&output);
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(
        report["diagnostics"]
            .to_string()
            .contains("no container runtime found")
    );
}

#[test]
fn memory_head_conflict_is_runtime_failure() {
    let home = TempDir::new().unwrap();
    let saved = run(
        home.path(),
        &[
            "memory",
            "save",
            "m",
            "--workflow-id",
            "w",
            "--payload-json",
            "{}",
        ],
    );
    success(&saved);
    let value: serde_json::Value = serde_json::from_slice(&saved.stdout).unwrap();
    let id = value["recordId"].as_i64().unwrap().to_string();
    let output = run(
        home.path(),
        &[
            "memory",
            "undo",
            "m",
            "--record-id",
            &id,
            "--expected-head-version",
            "99",
        ],
    );
    assert_eq!(output.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&output.stderr).contains("conflict"));
}

#[test]
fn container_storage_low_capacity_exits_three_after_report() {
    let home = TempDir::new().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["storage", "container"])
        .env("HOME", home.path().canonicalize().unwrap())
        .env(
            "XDG_CONFIG_HOME",
            home.path().canonicalize().unwrap().join(".config"),
        )
        .env("PATH", "/nonexistent")
        .env("NOKO_CONTAINER_MIN_FREE_MIB", "10485760000")
        .env_remove("NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB")
        .env_remove("NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS")
        .current_dir(home.path())
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(3));
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["status"], "low");
    assert!(
        report["diagnostics"]
            .to_string()
            .contains("no container runtime found")
    );
}

#[test]
fn container_storage_text_output_is_readable() {
    let home = TempDir::new().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["storage", "container", "--output", "text"])
        .env("HOME", home.path().canonicalize().unwrap())
        .env(
            "XDG_CONFIG_HOME",
            home.path().canonicalize().unwrap().join(".config"),
        )
        .env("PATH", "/nonexistent")
        .env_remove("NOKO_CONTAINER_MIN_FREE_MIB")
        .env_remove("NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB")
        .env_remove("NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS")
        .current_dir(home.path())
        .output()
        .unwrap();
    success(&output);
    let text = String::from_utf8(output.stdout).unwrap();
    assert!(text.starts_with("Container storage: "));
    assert!(text.contains("bytes available"));
    assert!(text.contains("no container runtime found"));
    assert!(!text.contains("\"capacity\":"));
}

#[test]
fn container_storage_project_policy_overrides_user_policy() {
    use std::os::unix::fs::PermissionsExt;
    let env = IsolatedNokoEnv::new();
    let project = TempDir::new().unwrap();
    env.set_config_with_extra(
        "[container_storage]\nminimum_free_mib=10\nbuild_cache_budget_mib=30\ncommand_timeout_seconds=90\n",
    );
    let config = project.path().join(".noko/config.toml");
    std::fs::create_dir_all(config.parent().unwrap()).unwrap();
    std::fs::set_permissions(
        config.parent().unwrap(),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::write(&config, "[container_storage]\nminimum_free_mib=20\n").unwrap();
    std::fs::set_permissions(config, std::fs::Permissions::from_mode(0o644)).unwrap();
    let output = env
        .command()
        .args([
            "storage",
            "container",
            "--working-dir",
            project.path().to_str().unwrap(),
        ])
        .env("NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB", "0")
        .env_remove("NOKO_CONTAINER_MIN_FREE_MIB")
        .env_remove("NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS")
        .output()
        .unwrap();
    success(&output);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["policy"]["minimumFreeMiB"], 20);
    assert!(value["policy"].get("buildCacheBudgetMiB").is_none());
    assert_eq!(value["policy"]["commandTimeoutSeconds"], 90);
}

fn doctor_with_fake_bwrap(banner: &str) -> serde_json::Value {
    use std::os::unix::fs::PermissionsExt;
    let home = TempDir::new().unwrap();
    let bin = home.path().canonicalize().unwrap().join("fakebin");
    std::fs::create_dir(&bin).unwrap();
    let script = bin.join("bwrap");
    std::fs::write(&script, format!("#!/bin/sh\necho '{banner}'\n")).unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    let canonical = home.path().canonicalize().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["doctor", "--output", "json"])
        .env("HOME", &canonical)
        .env("XDG_CONFIG_HOME", canonical.join(".config"))
        .env("NOKO_STATE_DIR", canonical.join("state"))
        .env("PATH", &bin)
        .current_dir(&canonical)
        .output()
        .expect("run noko");
    success(&output);
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn doctor_reports_detected_bwrap_version_against_the_requirement() {
    let old = doctor_with_fake_bwrap("bubblewrap 0.9.0");
    assert_eq!(old["bubblewrap_version"]["required"], "0.13.1");
    assert_eq!(old["bubblewrap_version"]["detected"], "bubblewrap 0.9.0");
    assert_eq!(old["bubblewrap_version"]["satisfied"], false);
    assert!(
        old["bubblewrap_version"]["advice"]
            .as_str()
            .unwrap()
            .contains("container sandbox backend")
    );
    let current = doctor_with_fake_bwrap("bubblewrap 0.13.1");
    assert_eq!(current["bubblewrap_version"]["satisfied"], true);
    assert!(current["bubblewrap_version"].get("advice").is_none());
}

#[test]
fn gc_output_text_prints_a_human_summary() {
    let home = TempDir::new().unwrap();
    let receipts = home.path().join(".noko/nokoapp/events/receipts");
    std::fs::create_dir_all(&receipts).unwrap();
    let marker = receipts.join("receipt");
    std::fs::write(&marker, "preserve").unwrap();
    make_old(&marker);
    let output = run(
        home.path(),
        &["gc", "--scope", "user", "--dry-run", "--output", "text"],
    );
    success(&output);
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(stdout.starts_with("gc (dry run)\n"), "{stdout}");
    assert!(stdout.contains("would delete: 1"), "{stdout}");
    assert!(serde_json::from_str::<serde_json::Value>(&stdout).is_err());
    assert!(!stdout.contains(['{', '}']), "{stdout}");
    for category in ["results:", "messages:", "logs:"] {
        assert!(
            stdout
                .lines()
                .any(|line| line.contains(category) && line.contains("state=")),
            "{stdout}"
        );
    }
    assert_eq!(std::fs::read(marker).unwrap(), b"preserve");
}
