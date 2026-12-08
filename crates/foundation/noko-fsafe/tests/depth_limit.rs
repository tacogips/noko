#![cfg(unix)]
use noko_fsafe::{FsafeError, MAX_DIRECTORY_DEPTH, Root, SyncMode};
use rustix::process::{Resource, Rlimit, getrlimit, setrlimit};
use std::path::Path;

/// Create `tree/d/d/...` with `depth` directories below `tree`.
fn nested(base: &Path, depth: usize) {
    std::fs::create_dir_all(base.join(format!("tree/{}", "d/".repeat(depth)))).unwrap();
}

fn fixture(depth: usize) -> (tempfile::TempDir, Root) {
    let temp = tempfile::tempdir().unwrap();
    nested(temp.path(), depth);
    let root = Root::open(temp.path(), false, None).unwrap();
    (temp, root)
}

fn assert_too_deep<T: std::fmt::Debug>(result: Result<T, FsafeError>) {
    assert!(
        matches!(result, Err(FsafeError::DepthExceeded)),
        "{result:?}"
    );
}

fn walk_all(root: &Root) {
    let tree = root.open_dir("tree").unwrap();
    assert_eq!(tree.inventory().unwrap().len(), MAX_DIRECTORY_DEPTH);
    assert_eq!(
        tree.inventory_bounded(10_000).unwrap().unwrap().len(),
        MAX_DIRECTORY_DEPTH
    );
    root.sync_tree("tree", SyncMode::StandardFsync).unwrap();
    root.copy_tree("tree", root, "copy").unwrap();
    let copy = root.open_dir("copy").unwrap();
    assert_eq!(copy.inventory().unwrap().len(), MAX_DIRECTORY_DEPTH);
    tree.seal_readonly().unwrap();
    root.seal_execution_readonly("copy").unwrap();
    root.remove_sealed_tree("copy").unwrap();
    root.remove_sealed_tree("tree").unwrap();
}

#[test]
fn every_walk_accepts_the_limit_with_a_constrained_descriptor_table() {
    const CHILD: &str = "NOKO_FSAFE_DEPTH_FD_CHILD";
    if std::env::var_os(CHILD).is_none() {
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "every_walk_accepts_the_limit_with_a_constrained_descriptor_table",
                "--nocapture",
            ])
            .env(CHILD, "1")
            .status()
            .unwrap();
        assert!(status.success());
        return;
    }
    let (_temp, root) = fixture(MAX_DIRECTORY_DEPTH);
    // One descriptor per level fits; two per level would not.
    let limit = Rlimit {
        current: Some(MAX_DIRECTORY_DEPTH as u64 + 64),
        maximum: getrlimit(Resource::Nofile).maximum,
    };
    setrlimit(Resource::Nofile, limit).unwrap();
    walk_all(&root);
}

#[test]
fn remove_tree_contents_accepts_the_limit() {
    let (_temp, root) = fixture(MAX_DIRECTORY_DEPTH);
    let tree = root.open_dir("tree").unwrap();
    tree.remove_tree_contents().unwrap();
    assert!(tree.inventory().unwrap().is_empty());
}

#[test]
fn read_walks_reject_one_level_past_the_limit() {
    let (_temp, root) = fixture(MAX_DIRECTORY_DEPTH + 1);
    let tree = root.open_dir("tree").unwrap();
    assert_too_deep(tree.inventory());
    assert_too_deep(tree.inventory_bounded(10_000));
    assert_too_deep(root.sync_tree("tree", SyncMode::StandardFsync));
    assert_too_deep(root.copy_tree("tree", &root, "copy"));
    // The entry budget still applies before the depth limit is reached.
    assert!(tree.inventory_bounded(3).unwrap().is_none());
}

#[test]
fn remove_walks_reject_one_level_past_the_limit() {
    let (_temp, root) = fixture(MAX_DIRECTORY_DEPTH + 1);
    assert_too_deep(root.open_dir("tree").unwrap().remove_tree_contents());
    assert_too_deep(root.remove_sealed_tree("tree"));
}

#[test]
fn seal_walks_reject_one_level_past_the_limit() {
    let (_temp, root) = fixture(MAX_DIRECTORY_DEPTH + 1);
    assert_too_deep(root.open_dir("tree").unwrap().seal_readonly());
    assert_too_deep(root.seal_execution_readonly("tree"));
}
