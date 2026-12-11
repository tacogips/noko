use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};

use noko_workflow::fanout::FanoutChangeTracking;
use serde_json::{Value, json};

use super::*;

const ID: &str = "0123abcd";

fn workspace() -> tempfile::TempDir {
    tempfile::tempdir().unwrap()
}

fn open(dir: &Path) -> EvidenceStore {
    EvidenceStore::open(dir, ID).unwrap()
}

fn select(paths: &[&str], artifacts: &[&str]) -> Selection {
    Selection {
        paths: paths.iter().map(|p| (*p).to_owned()).collect(),
        artifact_roots: artifacts.iter().map(|p| (*p).to_owned()).collect(),
    }
}

fn write(dir: &Path, path: &str, content: &str) {
    let path = dir.join(path);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, content).unwrap();
}

fn chmod(path: PathBuf, mode: u32) {
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
}

fn read_json(path: impl AsRef<Path>) -> Value {
    serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
}

fn observation<'a>(evidence: &'a Value, path: &str) -> &'a Value {
    evidence["observations"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["path"] == path)
        .unwrap()
}

fn rejection(dir: &Path, selection: &Selection) -> SnapshotFailure {
    open(dir)
        .capture(0, "b", selection, "before:work")
        .unwrap_err()
}

#[test]
fn selection_follows_pointer_shapes() {
    let tracking = FanoutChangeTracking {
        paths_from: "/paths".into(),
        artifact_roots_from: Some("/artifacts".into()),
        observation_inline_limit: None,
    };
    for item in [
        json!({"paths": ["a"]}),
        json!({"paths": ["a"], "artifacts": null}),
    ] {
        assert_eq!(
            resolve_selection(&item, &tracking).unwrap(),
            select(&["a"], &[])
        );
    }
    // Safety and limits are checked at capture time.
    assert!(resolve_selection(&json!({"paths": ["../x"]}), &tracking).is_ok());
    for (item, reason) in [
        (
            json!({}),
            "fanout changeTracking.pathsFrom must resolve to an array",
        ),
        (
            json!({"paths": [1]}),
            "fanout changeTracking paths must be strings",
        ),
        (
            json!({"paths": [], "artifacts": "a"}),
            "fanout changeTracking.artifactRootsFrom must resolve to an array",
        ),
        (
            json!({"paths": [], "artifacts": [1]}),
            "fanout changeTracking artifact roots must be strings",
        ),
    ] {
        let failure = resolve_selection(&item, &tracking).unwrap_err();
        assert_eq!(failure.code, FailureCode::InvalidOutput);
        assert_eq!(failure.to_string(), format!("invalid_output: {reason}"));
    }
}

#[test]
fn record_keeps_shape_content_and_private_modes() {
    let dir = workspace();
    write(dir.path(), "src/a", "abc");
    let store = open(dir.path());
    let selection = select(&["src", "gone/deeper", "src"], &[]);
    let first = store
        .capture(3, "b", &selection, "fanout-dispatch")
        .unwrap();
    let second = store.capture(3, "b", &selection, "after:work").unwrap();
    assert!(first.is_absolute() && first < second);
    let record = read_json(&first);
    assert_eq!(record["branchId"], "b");
    assert_eq!(record["stepId"], "fanout-dispatch");
    assert_eq!(record["roots"], json!(["gone/deeper", "src"]));
    assert_eq!(record["artifactRoots"], json!([]));
    assert_eq!(record["artifactPath"], first.to_str().unwrap());
    assert_eq!(record["files"]["gone/deeper"], json!({"kind": "missing"}));
    assert_eq!(record["files"]["src"]["children"], json!(["a"]));
    assert_eq!(record["files"]["src/a"]["contentBase64"], "YWJj");
    assert_eq!(
        record["files"]["src/a"]["sha256"],
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
    assert_eq!(record["summary"]["sourceBytes"], 3);
    assert_eq!(record["summary"]["limits"]["sourceEntries"], 512);
    let mode = |path: &Path| fs::metadata(path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(&first), 0o600);
    assert_eq!(mode(first.parent().unwrap()), 0o700);
}

#[test]
fn drift_is_observed_and_aggregated_after_reopen() {
    let dir = workspace();
    for name in ["modified", "mode", "removed", "kind"] {
        write(dir.path(), &format!("src/{name}"), "one");
    }
    chmod(dir.path().join("src/mode"), 0o644);
    let selection = select(&["src", "added"], &[]);
    let store = open(dir.path());
    let first = store.capture(1, "z", &selection, "before:work").unwrap();
    let second = store.capture(1, "z", &selection, "after:work").unwrap();
    let other = store
        .capture(2, "a", &select(&["added"], &[]), "fanout-dispatch")
        .unwrap();
    drop(store);

    write(dir.path(), "src/modified", "two");
    chmod(dir.path().join("src/mode"), 0o600);
    fs::remove_file(dir.path().join("src/removed")).unwrap();
    fs::remove_file(dir.path().join("src/kind")).unwrap();
    fs::create_dir(dir.path().join("src/kind")).unwrap();
    write(dir.path(), "added", "new");

    let evidence = open(dir.path()).reduce(None).unwrap();
    assert_eq!(
        evidence["artifactPaths"],
        json!([other, first, second]),
        "ordered by branch id, then capture order"
    );
    for (path, reason) in [
        ("src", "directory-membership-drift"),
        ("src/modified", "content-or-mode-drift"),
        ("src/mode", "content-or-mode-drift"),
        ("src/removed", "entry-removed"),
        ("src/kind", "entry-kind-drift"),
    ] {
        let item = observation(&evidence, path);
        assert_eq!(item["reason"], reason, "{path}");
        assert_eq!(item["reasons"], json!([reason]));
        assert_eq!(item["occurrences"], 2);
        assert_eq!(item["firstStepId"], "before:work");
        assert_eq!(item["lastStepId"], "after:work");
        assert_eq!(item["firstSnapshotPath"], first.to_str().unwrap());
        assert_eq!(item["lastSnapshotPath"], second.to_str().unwrap());
    }
    assert_eq!(evidence["observations"][0]["branchId"], "a");
    assert_eq!(evidence["observations"][0]["reason"], "entry-added");
    assert_eq!(evidence["observationCount"], 7);
    assert_eq!(evidence["observationOccurrenceCount"], 13);
    assert_eq!(evidence["inlineObservationCount"], 7);
    assert_eq!(evidence["observationsTruncated"], false);
    assert_eq!(
        evidence["observationCountsByBranch"],
        json!({"a": {"total": 1, "inline": 1}, "z": {"total": 6, "inline": 6}})
    );
    assert_eq!(evidence["hasDrift"], true);
    assert_eq!(evidence["requiresSemanticReview"], true);
    assert_eq!(evidence["observationBoundary"], "workflow-node");
    assert_eq!(evidence["complete"], true);
    assert_eq!(evidence["captureFailures"], json!([]));
    assert_eq!(evidence["limits"]["observationInline"], 200);
    assert_eq!(evidence.as_object().unwrap().len(), 15);
    assert_eq!(reduce_failure_description(&evidence), None);

    for (limit, inline, effective) in [(0, 0, 0), (2, 2, 2), (u64::MAX, 7, 10_000)] {
        let evidence = open(dir.path()).reduce(Some(limit)).unwrap();
        assert_eq!(evidence["inlineObservationCount"], inline);
        assert_eq!(evidence["observations"].as_array().unwrap().len(), inline);
        assert_eq!(evidence["observationCount"], 7);
        assert_eq!(evidence["observationsTruncated"], inline < 7);
        assert_eq!(evidence["limits"]["observationInline"], effective);
        let full = read_json(evidence["observationsPath"].as_str().unwrap());
        assert_eq!(full["observations"].as_array().unwrap().len(), 7);
        assert_eq!(
            full["observations"][1]["occurrenceDetails"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
    }
}

#[test]
fn artifact_manifests_detect_drift_without_copying_content() {
    let dir = workspace();
    write(dir.path(), "src/a", "a");
    write(dir.path(), "cache/sub/blob", "secretbytes");
    write(dir.path(), "same-members/blob", "x");
    write(dir.path(), "tool", "binary");
    symlink("/nonexistent", dir.path().join("cache/link")).unwrap();
    let selection = select(&["src"], &["cache", "same-members", "tool", "later"]);
    let record = open(dir.path())
        .capture(0, "b", &selection, "before:work")
        .unwrap();
    let text = fs::read_to_string(&record).unwrap();
    assert!(!text.contains("c2VjcmV0Ynl0ZXM") && !text.contains("YmluYXJ5"));
    let manifest = &read_json(&record)["artifacts"]["cache"];
    for (key, expected) in [
        ("entryCount", 3),
        ("files", 1),
        ("directories", 1),
        ("symlinks", 1),
        ("other", 0),
        ("regularFileBytes", 11),
        ("scanLimit", 200_000),
    ] {
        assert_eq!(manifest[key], expected, "{key}");
    }
    assert_eq!(manifest["scanTruncated"], false);
    let size = |path: &str| {
        fs::symlink_metadata(dir.path().join(path))
            .map(|m| std::os::unix::fs::MetadataExt::size(&m))
            .unwrap()
    };
    // Sorted siblings first, then each subdirectory.
    let framed = format!(
        "l {} 4:link\nd {} 3:sub\nf 11 8:sub/blob\n",
        size("cache/link"),
        size("cache/sub")
    );
    let digest = ring::digest::digest(&ring::digest::SHA256, framed.as_bytes());
    assert_eq!(
        manifest["membershipSha256"],
        super::snapshot::hex(digest.as_ref())
    );

    write(dir.path(), "cache/new", "n");
    chmod(dir.path().join("same-members"), 0o711);
    write(dir.path(), "tool", "other!");
    write(dir.path(), "later", "now");
    let evidence = open(dir.path()).reduce(None).unwrap();
    for (path, reason) in [
        ("cache", "artifact-membership-drift"),
        ("same-members", "content-or-mode-drift"),
        ("tool", "artifact-content-drift"),
        ("later", "entry-added"),
    ] {
        let item = observation(&evidence, path);
        assert_eq!(item["selection"], "artifact");
        assert_eq!(item["reason"], reason, "{path}");
    }
    assert_eq!(evidence["observationCount"], 4);
}

#[test]
fn unsafe_paths_are_rejected() {
    let dir = workspace();
    for path in [
        "/abs", "..", "a/../b", "./a", "a//b", "a/", "", ".git", "a/.git/c", "a\0b",
    ] {
        for selection in [select(&[path], &[]), select(&["src"], &[path])] {
            let failure = rejection(dir.path(), &selection);
            assert_eq!(failure.reason, "unsafe fanout change tracking path");
            assert_eq!(failure.code, FailureCode::PolicyBlocked);
        }
    }
    write(dir.path(), "repo/.git/config", "x");
    let failure = rejection(dir.path(), &select(&["repo"], &[]));
    assert_eq!(failure.context.path.as_deref(), Some("repo/.git"));
    assert_eq!(failure.context.root.as_deref(), Some("repo"));
}

#[test]
fn overlapping_and_oversized_selections_are_rejected() {
    let dir = workspace();
    let evidence = format!("tmp/noko-fanout/{ID}");
    for (paths, artifacts, reason) in [
        (
            vec!["tmp"],
            vec![],
            "fanout selection contains its evidence directory",
        ),
        (
            vec![evidence.as_str()],
            vec![],
            "fanout selection contains its evidence directory",
        ),
        (
            vec!["src"],
            vec!["tmp/noko-fanout"],
            "fanout artifact selection contains its evidence directory",
        ),
        (
            vec!["x"],
            vec!["x"],
            "fanout artifact root duplicates a source snapshot path",
        ),
        (
            vec!["x"],
            vec!["x/y"],
            "fanout artifact root is inside a source snapshot root",
        ),
        (vec!["s"], vec!["x", "x/y"], "fanout artifact roots overlap"),
        (
            vec![],
            vec![],
            "fanout change tracking requires 1...512 paths",
        ),
        (
            vec!["p"; 513],
            vec![],
            "fanout change tracking requires 1...512 paths",
        ),
        (
            vec!["s"],
            vec!["x"; 65],
            "fanout change tracking requires at most 64 artifact roots",
        ),
    ] {
        let failure = rejection(dir.path(), &select(&paths, &artifacts));
        assert_eq!(failure.reason, reason);
        assert_eq!(failure.code, FailureCode::PolicyBlocked);
    }
}

#[test]
fn symlinks_and_special_entries_are_refused() {
    let dir = workspace();
    write(dir.path(), "real/file", "x");
    symlink("real", dir.path().join("link")).unwrap();
    write(dir.path(), "tree/a", "x");
    symlink("a", dir.path().join("tree/inner")).unwrap();
    for (selection, path) in [
        (select(&["link"], &[]), "link"),
        (select(&["link/file"], &[]), "link"),
        (select(&["real"], &["link"]), "link"),
        (select(&["tree"], &[]), "tree/inner"),
    ] {
        let failure = rejection(dir.path(), &selection);
        assert_eq!(
            failure.reason,
            "fanout change tracking refuses symlink ancestry"
        );
        assert_eq!(failure.context.path.as_deref(), Some(path));
    }
    let _socket = std::os::unix::net::UnixListener::bind(dir.path().join("s")).unwrap();
    assert_eq!(
        rejection(dir.path(), &select(&["s"], &[])).reason,
        "fanout snapshot refuses special entries"
    );
    assert_eq!(
        rejection(dir.path(), &select(&["real"], &["s"])).reason,
        "fanout artifact root refuses special entries"
    );

    let outside = workspace();
    let other = workspace();
    symlink(outside.path(), other.path().join("tmp")).unwrap();
    let failure = EvidenceStore::open(other.path(), ID).unwrap_err();
    assert_eq!(
        failure.to_string(),
        "policy_blocked: fanout change tracking refuses symlink ancestry \
         [phase=evidence-directory path=tmp]"
    );
    assert_eq!(fs::read_dir(outside.path()).unwrap().count(), 0);
    assert!(EvidenceStore::open(other.path(), "../x").is_err());
}

#[test]
fn unreadable_entries_are_refused() {
    let dir = workspace();
    write(dir.path(), "locked", "x");
    chmod(dir.path().join("locked"), 0o000);
    fs::create_dir(dir.path().join("nosearch")).unwrap();
    chmod(dir.path().join("nosearch"), 0o600);
    // A privileged user can read regardless of mode bits.
    if fs::read(dir.path().join("locked")).is_err() {
        for path in ["locked", "nosearch"] {
            assert_eq!(
                rejection(dir.path(), &select(&[path], &[])).reason,
                "fanout snapshot refuses unreadable entries"
            );
            assert_eq!(
                rejection(dir.path(), &select(&["s"], &[path])).reason,
                "fanout artifact root refuses unreadable entries"
            );
        }
    }
    chmod(dir.path().join("nosearch"), 0o700);
}

#[test]
fn limit_diagnostics_survive_reopen() {
    let dir = workspace();
    let large = fs::File::create(dir.path().join("large")).unwrap();
    large.set_len(SOURCE_FILE_BYTE_LIMIT + 1).unwrap();
    for index in 0..SOURCE_ENTRY_LIMIT {
        write(dir.path(), &format!("many/{index:04}"), "");
    }
    for index in 0..9 {
        let file = fs::File::create(dir.path().join(format!("big{index}"))).unwrap();
        file.set_len(SOURCE_FILE_BYTE_LIMIT).unwrap();
    }
    let store = open(dir.path());
    let failure = store
        .capture(0, "alpha", &select(&["large"], &[]), "before:build")
        .unwrap_err();
    assert_eq!(
        failure.to_string(),
        "policy_blocked: fanout change tracking requires files up to 8 MB \
         [branch=alpha node=build phase=before-node selection=source root=large path=large \
         observed=8000001 limit=8000000]"
    );
    let failure = store
        .capture(0, "alpha", &select(&["many"], &[]), "after:build")
        .unwrap_err();
    assert_eq!(
        failure.to_string(),
        "policy_blocked: fanout snapshot exceeds 512 entries \
         [branch=alpha node=build phase=after-node selection=source root=many path=many/0511 \
         observed=513 limit=512]"
    );
    let names: Vec<String> = (0..9).map(|index| format!("big{index}")).collect();
    let selection = Selection {
        paths: names,
        artifact_roots: Vec::new(),
    };
    let failure = store
        .capture(1, "beta", &selection, "fanout-dispatch")
        .unwrap_err();
    assert_eq!(failure.reason, "fanout snapshot exceeds 64 MB");
    assert_eq!(failure.context.observed, Some(72_000_000));
    drop(store);

    let evidence = open(dir.path()).reduce(None).unwrap();
    let failures = evidence["captureFailures"].as_array().unwrap();
    assert_eq!(failures.len(), 3);
    assert_eq!(
        failures[0],
        json!({
            "reason": "fanout change tracking requires files up to 8 MB",
            "code": "policy_blocked", "stepId": "before:build", "phase": "before-node",
            "branchId": "alpha", "node": "build", "selection": "source", "root": "large",
            "path": "large", "observed": 8_000_001, "limit": 8_000_000,
        })
    );
    assert_eq!(failures[2]["phase"], "fanout-dispatch");
    assert!(failures[2].get("node").is_none());
    assert_eq!(evidence["complete"], true);
    assert_eq!(evidence["artifactPaths"], json!([]));
}

#[test]
fn reduce_failures_keep_sibling_evidence() {
    let dir = workspace();
    write(dir.path(), "grow/a", "a");
    write(dir.path(), "parent/child", "a");
    write(dir.path(), "ok", "a");
    let store = open(dir.path());
    for (index, branch, path) in [(0, "a", "grow"), (1, "b", "parent/child"), (2, "c", "ok")] {
        store
            .capture(index, branch, &select(&[path], &[]), "before:work")
            .unwrap();
    }
    for index in 0..SOURCE_ENTRY_LIMIT {
        write(dir.path(), &format!("grow/{index:04}"), "");
    }
    fs::remove_dir_all(dir.path().join("parent")).unwrap();
    write(dir.path(), "parent", "now a file");
    write(dir.path(), "ok", "b");
    let evidence_dir = dir.path().join("tmp/noko-fanout").join(ID);
    fs::write(evidence_dir.join("record-0000000009-0000000000.json"), "{").unwrap();

    let evidence = open(dir.path()).reduce(None).unwrap();
    assert_eq!(evidence["complete"], false);
    assert_eq!(evidence["observationCount"], 1);
    assert_eq!(evidence["artifactPaths"].as_array().unwrap().len(), 3);
    let failures = evidence["reduceFailures"].as_array().unwrap();
    assert_eq!(failures.len(), 3);
    assert_eq!(
        failures[0]["reason"],
        "fanout evidence record is unreadable"
    );
    assert_eq!(failures[0]["path"], "record-0000000009-0000000000.json");
    assert_eq!(failures[1]["reason"], "fanout snapshot exceeds 512 entries");
    assert_eq!(failures[1]["phase"], "reduce");
    assert_eq!(failures[1]["node"], "work");
    assert_eq!(failures[1]["branchId"], "a");
    assert!(
        failures[2]["reason"]
            .as_str()
            .unwrap()
            .starts_with("fanout reduce could not re-observe the tree: ")
    );
    assert_eq!(
        reduce_failure_description(&evidence).unwrap(),
        "fanout evidence record is unreadable [phase=reduce \
         path=record-0000000009-0000000000.json] (+2 more)"
    );
}

#[test]
fn unwritable_observation_list_is_a_reduce_failure() {
    let dir = workspace();
    let store = open(dir.path());
    let evidence_dir = dir.path().join("tmp/noko-fanout").join(ID);
    fs::create_dir(evidence_dir.join("observations.json")).unwrap();
    let evidence = store.reduce(None).unwrap();
    assert_eq!(evidence["observationsPath"], Value::Null);
    assert_eq!(evidence["complete"], false);
    assert_eq!(evidence["reduceFailures"][0]["path"], "observations.json");
}

#[test]
fn concurrent_changes_are_retryable() {
    fn assert_shared<T: Send + Sync>() {}
    assert_shared::<EvidenceStore>();
    for (label, selection, target) in [
        ("file:src/a", select(&["src"], &[]), "src/a"),
        ("directory:src", select(&["src"], &[]), "src/late"),
        ("artifact-file:tool", select(&["src"], &["tool"]), "tool"),
        (
            "artifact-directory:cache",
            select(&["src"], &["cache"]),
            "cache/late",
        ),
    ] {
        let dir = workspace();
        write(dir.path(), "src/a", "a");
        write(dir.path(), "tool", "t");
        write(dir.path(), "cache/a", "a");
        let mut store = open(dir.path());
        let changed = dir.path().join(target);
        store.hook = Some(Box::new(move |seen| {
            if seen == label {
                fs::write(&changed, "changed content").unwrap();
            }
        }));
        let failure = store
            .capture(0, "b", &selection, "before:work")
            .unwrap_err();
        assert_eq!(
            failure.reason, "entry changed during fanout snapshot; retry",
            "{label}"
        );
        assert_eq!(failure.code, FailureCode::ProviderError);
        assert_eq!(failure.context.retryable, Some(true));
        assert_eq!(
            store.reduce(None).unwrap()["captureFailures"][0]["retryable"],
            true
        );
    }
}
