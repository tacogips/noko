#[path = "support/bundle.rs"]
mod bundle;

#[test]
fn verified_bundle_produces_proof_and_wrong_head_is_rejected() {
    let (path, head) = bundle::fixture();
    let item = noko_tasks::WorkItemId(uuid::Uuid::now_v7());
    let _proof = bundle::proof(&item, 1);
    let wrong = if head == "0".repeat(40) {
        "1".repeat(40)
    } else {
        "0".repeat(40)
    };
    assert!(
        noko_tasks::validate_git_bundle_delta(
            path,
            &wrong,
            path.parent().unwrap(),
            &std::env::temp_dir(),
            &item,
            1
        )
        .is_err()
    );
    assert!(
        noko_tasks::validate_git_bundle_delta(
            path,
            "bare-head",
            path.parent().unwrap(),
            &std::env::temp_dir(),
            &item,
            1
        )
        .is_err()
    );
}

#[test]
fn validates_delta_with_prerequisite_in_integration_base() {
    use std::process::Command;
    let root = tempfile::tempdir().unwrap();
    let run = |args: &[&str]| {
        let output = Command::new("git")
            .current_dir(root.path())
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", root.path())
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_AUTHOR_NAME", "Synthetic")
            .env("GIT_AUTHOR_EMAIL", "author@example.invalid")
            .env("GIT_COMMITTER_NAME", "Synthetic")
            .env("GIT_COMMITTER_EMAIL", "author@example.invalid")
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap().trim().to_owned()
    };
    run(&["init", "source"]);
    run(&["-C", "source", "commit", "--allow-empty", "-m", "base"]);
    run(&["clone", "--bare", "source", "base.git"]);
    let base = run(&["-C", "source", "rev-parse", "HEAD"]);
    run(&["-C", "source", "commit", "--allow-empty", "-m", "delta"]);
    let head = run(&["-C", "source", "rev-parse", "HEAD"]);
    let path = root.path().join("delta.bundle");
    run(&[
        "-C",
        "source",
        "bundle",
        "create",
        path.to_str().unwrap(),
        "HEAD",
        &format!("^{base}"),
    ]);
    let item = noko_tasks::WorkItemId(uuid::Uuid::now_v7());
    assert!(
        noko_tasks::validate_git_bundle_delta(
            &path,
            &head,
            &root.path().join("base.git"),
            &std::env::temp_dir(),
            &item,
            1
        )
        .is_ok()
    );
}
