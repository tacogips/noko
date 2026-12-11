//! A temporary repository with a local bare remote. No network is used.
use std::{
    path::{Path, PathBuf},
    process::Command,
};

pub fn git(directory: &Path, arguments: &[&str]) -> String {
    let output = Command::new("git")
        .current_dir(directory)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .args(arguments)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "git {arguments:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout)
        .unwrap()
        .trim_end()
        .to_owned()
}

/// `work` has one pushed commit, tracks `remote.git` and holds an untracked `a.txt`.
pub struct Repository {
    pub work: PathBuf,
    pub remote: PathBuf,
}

impl Repository {
    pub fn new(root: &Path, identity: bool) -> Self {
        let work = root.join("work");
        let remote = root.join("remote.git");
        std::fs::create_dir(&work).unwrap();
        std::fs::create_dir(&remote).unwrap();
        git(&remote, &["init", "--bare", "--initial-branch=main"]);
        git(&work, &["init", "--initial-branch=main"]);
        std::fs::write(work.join("base.txt"), "base\n").unwrap();
        git(&work, &["add", "base.txt"]);
        git(
            &work,
            &[
                "-c",
                "user.name=Base",
                "-c",
                "user.email=base@example.invalid",
                "commit",
                "-m",
                "base",
            ],
        );
        git(
            &work,
            &["remote", "add", "origin", remote.to_str().unwrap()],
        );
        git(&work, &["push", "-u", "origin", "main"]);
        if identity {
            git(&work, &["config", "user.name", "Fixture Author"]);
            git(&work, &["config", "user.email", "fixture@example.invalid"]);
        }
        std::fs::write(work.join("a.txt"), "change\n").unwrap();
        Self { work, remote }
    }
}

/// `compose -> commit [-> push]`, with the message and files taken from the inbox.
pub fn workflow(push: bool, allow_commit: bool) -> String {
    let mut nodes = vec![
        serde_json::json!({"id":"compose", "kind":"plugin", "pluginId":"noko/json-compose",
            "version":"1", "config":{"payload":{"commitMessage":"fixture commit",
            "committedFiles":["a.txt"]}}}),
        serde_json::json!({"id":"commit", "kind":"plugin", "pluginId":"noko/git-commit",
            "version":"1", "config":{"allowCommit":allow_commit,
            "commitMessageTemplate":"{{inbox.latest.output.payload.commitMessage}}",
            "committedFilesTemplate":"{{inbox.latest.output.payload.committedFiles}}"}}),
    ];
    let mut steps = vec![
        serde_json::json!({"id":"compose", "nodeId":"compose"}),
        serde_json::json!({"id":"commit", "nodeId":"commit"}),
    ];
    let mut transitions = vec![serde_json::json!({"fromStepId":"compose",
        "target":{"kind":"local", "toStepId":"commit"}})];
    if push {
        nodes.push(
            serde_json::json!({"id":"push", "kind":"plugin", "pluginId":"noko/git-push",
            "version":"1", "config":{"allowPush":true,
            "expectedCommitHashTemplate":"{{inbox.latest.output.payload.git.commitHash}}"}}),
        );
        steps.push(serde_json::json!({"id":"push", "nodeId":"push"}));
        transitions.push(serde_json::json!({"fromStepId":"commit",
            "target":{"kind":"local", "toStepId":"push"}}));
    }
    serde_json::json!({"id":"gitfixture", "nodes":nodes, "steps":steps, "transitions":transitions})
        .to_string()
}
