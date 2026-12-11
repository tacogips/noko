use std::{
    path::{Path, PathBuf},
    process::Command,
    sync::OnceLock,
};

pub fn fixture() -> (&'static Path, &'static str) {
    static FIXTURE: OnceLock<(tempfile::TempDir, PathBuf, String)> = OnceLock::new();
    let (_, bundle, head) = FIXTURE.get_or_init(|| {
        let temp = tempfile::tempdir().unwrap();
        let run = |args: &[&str]| {
            let output = Command::new("git")
                .current_dir(temp.path())
                .env_clear()
                .env("PATH", "/usr/bin:/bin")
                .env("HOME", temp.path())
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
        run(&["init", "."]);
        run(&["commit", "--allow-empty", "-m", "fixture"]);
        let head = run(&["rev-parse", "HEAD"]);
        let bundle = temp.path().join("fixture.bundle");
        run(&["bundle", "create", bundle.to_str().unwrap(), "HEAD"]);
        (temp, bundle, head)
    });
    (bundle, head)
}
pub fn proof(item: &noko_tasks::WorkItemId, epoch: u64) -> noko_tasks::ValidatedBundle {
    let (bundle, head) = fixture();
    noko_tasks::validate_git_bundle_delta(
        bundle,
        head,
        bundle.parent().unwrap(),
        &std::env::temp_dir(),
        item,
        epoch,
    )
    .unwrap()
}
