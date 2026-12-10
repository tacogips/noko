//! Git steps under a step timeout, with git slowed by a hook.
use super::*;
use noko_runner::dispatch::{AttemptExecutionContext, MonitoredNodeAdapter};
use noko_session::{AdapterFuture, FailureKind, NodeOutcome, NodePayload};
use std::{path::PathBuf, process::Command, sync::Arc, time::Duration};

/// The push step is a handful of git commands.
const PUSH_TIMEOUT_MS: u64 = 30_000;

/// Commit finalization is many git commands and its duration follows host load,
/// so the commit step's timeout is measured: twice an unhindered run.
async fn commit_timeout_ms() -> u64 {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = Repository::new(&root, true);
    let started = std::time::Instant::now();
    let definition = package(&root, false, None);
    let snapshot = launch(&root, &repository, request(definition, None))
        .await
        .unwrap();
    assert_eq!(snapshot.status, SessionStatus::Completed);
    // Stay below the grant's own 300 s bound, so that the step timeout fires.
    (started.elapsed() * 2 + Duration::from_secs(20))
        .min(Duration::from_secs(280))
        .as_millis()
        .try_into()
        .unwrap()
}

/// A hook that records its process id and then blocks when `condition` holds.
fn slow_hook(directory: &Path, name: &str, condition: &str) -> PathBuf {
    std::fs::create_dir_all(directory).unwrap();
    let marker = directory.join("pid");
    let hook = directory.join(name);
    std::fs::write(
        &hook,
        format!(
            "#!/bin/sh\nif {condition}; then\n  echo $$ > '{}'\n  exec /bin/sleep 600\nfi\n\
             exit 0\n",
            marker.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
    marker
}

/// The hook ran and its process is gone.
fn assert_killed(marker: &Path) {
    let pid = std::fs::read_to_string(marker).expect("the hook did not run");
    for _ in 0..100 {
        if !Command::new("/bin/kill")
            .args(["-0", pid.trim()])
            .output()
            .unwrap()
            .status
            .success()
        {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("hook process {} survived the timeout", pid.trim());
}

fn assert_no_locks(repository: &Path) {
    for lock in [
        "index.lock",
        "HEAD.lock",
        "packed-refs.lock",
        "refs/heads/main.lock",
    ] {
        assert!(!repository.join(lock).exists(), "{lock} remains");
    }
}

/// Stands in for the agent that writes the commit message.
struct Composer;

impl MonitoredNodeAdapter for Composer {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        _: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async {
            let reply = serde_json::json!({"commitMessage": "fixture commit",
                "committedFiles": ["a.txt"]});
            Ok(NodeOutcome {
                output: serde_json::json!({"text": reply.to_string()}),
            })
        })
    }
}

/// An installed package's shape: `defaults.nodeTimeoutMs`, an agent step and
/// the Riela git add-ons. `slowed` shortens one step's timeout.
fn package(root: &Path, push: bool, slowed: Option<(&str, u64)>) -> String {
    use serde_json::json;
    std::fs::create_dir_all(root.join("flow/nodes")).unwrap();
    std::fs::write(
        root.join("flow/nodes/compose.json"),
        json!({"id":"compose", "executionBackend":"codex-agent", "model":"synthetic-model",
            "variables":{}, "promptTemplate":"Describe the change.",
            "output":{"jsonSchema":{"type":"object",
                "required":["commitMessage", "committedFiles"], "properties":{
                "commitMessage":{"type":"string"},
                "committedFiles":{"type":"array", "items":{"type":"string"}}}}}})
        .to_string(),
    )
    .unwrap();
    let mut nodes = vec![
        json!({"id":"compose", "nodeFile":"nodes/compose.json"}),
        json!({"id":"commit", "addon":{"name":"riela/git-commit", "version":"1",
            "config":{"allowCommit":true,
            "commitMessageTemplate":"{{inbox.latest.output.payload.commitMessage}}",
            "committedFilesTemplate":"{{inbox.latest.output.payload.committedFiles}}"}}}),
    ];
    let mut steps = vec![
        json!({"id":"compose", "nodeId":"compose", "transitions":[{"toStepId":"commit"}]}),
        json!({"id":"commit", "nodeId":"commit"}),
    ];
    if push {
        nodes.push(
            json!({"id":"push", "addon":{"name":"riela/git-push", "version":"1",
            "config":{"allowPush":true,
            "expectedCommitHashTemplate":"{{inbox.latest.output.payload.git.commitHash}}"}}}),
        );
        steps[1]["transitions"] = json!([{"toStepId":"push"}]);
        steps.push(json!({"id":"push", "nodeId":"push"}));
    }
    for step in &mut steps {
        if let Some((id, timeout)) = slowed
            && step["id"] == id
        {
            step["timeoutMs"] = timeout.into();
        }
    }
    json!({"workflowId":"gitfixture", "defaults":{"nodeTimeoutMs":600_000},
        "entryStepId":"compose", "nodes":nodes, "steps":steps})
    .to_string()
}

fn request<'a>(definition: String, test_hooks: Option<&'static Path>) -> Launch<'a> {
    Launch {
        definition,
        agent: Some(Arc::new(Composer)),
        env: &[],
        test_hooks,
    }
}

/// Run until the step times out and return its failure reason.
async fn timed_out(
    root: &Path,
    repository: &Repository,
    definition: String,
    test_hooks: Option<&'static Path>,
    step: &str,
) -> String {
    let snapshot = launch(root, repository, request(definition, test_hooks))
        .await
        .unwrap();
    assert_eq!(snapshot.status, SessionStatus::Failed);
    let execution = snapshot.executions.last().unwrap();
    assert_eq!(
        execution.step_id.as_str(),
        step,
        "{:?}",
        execution.failure_reason
    );
    assert_eq!(execution.failure_kind, Some(FailureKind::NodeTimeout));
    execution.failure_reason.clone().unwrap()
}

async fn slow_commit(state: &str) -> (tempfile::TempDir, Repository, String, String) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = Repository::new(&root, true);
    let base = git(&repository.work, &["rev-parse", "HEAD"]);
    // The fixture leaks one path so that the opt-in can hold it by reference.
    let hooks: &'static Path = Box::leak(root.join("hooks").into_boxed_path());
    let marker = slow_hook(
        hooks,
        "reference-transaction",
        &format!("[ \"$1\" = {state} ]"),
    );
    let definition = package(&root, false, Some(("commit", commit_timeout_ms().await)));
    let reason = timed_out(&root, &repository, definition, Some(hooks), "commit").await;
    assert_killed(&marker);
    assert_no_locks(&repository.work.join(".git"));
    (temp, repository, base, reason)
}

#[tokio::test]
async fn a_commit_timed_out_before_the_ref_update_changes_nothing() {
    let (_temp, repository, base, reason) = slow_commit("prepared").await;
    assert_eq!(git(&repository.work, &["rev-parse", "HEAD"]), base);
    assert_eq!(
        git(&repository.work, &["diff", "--cached", "--name-only"]),
        ""
    );
    assert_eq!(
        reason,
        "step deadline exceeded: adapter: git commit cancelled: refs/heads/main was not \
         updated; no git lock file remains"
    );
}

#[tokio::test]
async fn a_commit_timed_out_after_the_ref_update_reports_the_stale_index() {
    let (_temp, repository, base, reason) = slow_commit("committed").await;
    let head = git(&repository.work, &["rev-parse", "HEAD"]);
    assert_eq!(git(&repository.work, &["rev-parse", "HEAD^"]), base);
    assert!(
        reason.contains(&format!("refs/heads/main advanced to {head}")),
        "{reason}"
    );
    assert!(reason.contains("index was not updated"), "{reason}");
    assert!(reason.contains("no git lock file remains"), "{reason}");
}

#[tokio::test]
async fn a_push_timed_out_in_the_remote_hook_is_killed() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = Repository::new(&root, true);
    let remote_head = git(&repository.remote, &["rev-parse", "main"]);
    let marker = slow_hook(&repository.remote.join("hooks"), "pre-receive", "true");
    let definition = package(&root, true, Some(("push", PUSH_TIMEOUT_MS)));
    let reason = timed_out(&root, &repository, definition, None, "push").await;
    assert_killed(&marker);
    assert_no_locks(&repository.work.join(".git"));
    assert_no_locks(&repository.remote);
    assert_eq!(git(&repository.remote, &["rev-parse", "main"]), remote_head);
    let head = git(&repository.work, &["rev-parse", "HEAD"]);
    assert_eq!(
        reason,
        format!(
            "step deadline exceeded: adapter: git push cancelled; the remote may or may not \
             have received {head}"
        )
    );
}

#[tokio::test]
async fn git_steps_complete_within_a_node_timeout() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = Repository::new(&root, true);
    let definition = package(&root, true, None);
    let snapshot = launch(&root, &repository, request(definition, None))
        .await
        .unwrap();
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert_eq!(
        git(&repository.remote, &["rev-parse", "main"]),
        git(&repository.work, &["rev-parse", "HEAD"])
    );
}
