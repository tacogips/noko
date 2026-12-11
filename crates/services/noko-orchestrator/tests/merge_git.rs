#[path = "support/autonomy.rs"]
mod autonomy;
use noko_orchestrator::merge_queue::{
    MergeError, MergeWorkspace, Preparation,
    git::{GitMergeWorkspace, GitOutput, SandboxRunner},
};
use noko_tasks::TopicId;
use std::{
    io::Write,
    path::Path,
    process::{Command, Stdio},
    sync::Arc,
};
use tempfile::TempDir;

struct TestRunner {
    fail_gate: bool,
}
impl SandboxRunner for TestRunner {
    fn git(&self, dir: &Path, args: &[String], stdin: &[u8]) -> Result<GitOutput, MergeError> {
        let mut command = Command::new("/usr/bin/git");
        command
            .current_dir(dir)
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", dir)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_AUTHOR_NAME", "Synthetic")
            .env("GIT_AUTHOR_EMAIL", "author@example.invalid")
            .env("GIT_COMMITTER_NAME", "Synthetic")
            .env("GIT_COMMITTER_EMAIL", "author@example.invalid")
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let mut child = command
            .spawn()
            .map_err(|e| MergeError::Workspace(e.to_string()))?;
        child
            .stdin
            .take()
            .ok_or_else(|| MergeError::Workspace("missing stdin".into()))?
            .write_all(stdin)
            .map_err(|e| MergeError::Workspace(e.to_string()))?;
        let output = child
            .wait_with_output()
            .map_err(|e| MergeError::Workspace(e.to_string()))?;
        Ok(GitOutput {
            success: output.status.success(),
            exit_code: output.status.code().unwrap_or(-1),
            stdout: output.stdout,
            stderr: output.stderr,
        })
    }
    fn test_gate(&self, _: &Path) -> Result<GitOutput, MergeError> {
        Ok(GitOutput {
            success: !self.fail_gate,
            exit_code: i32::from(self.fail_gate),
            stdout: Vec::new(),
            stderr: b"synthetic gate failure".to_vec(),
        })
    }
}
fn git(dir: &Path, args: &[&str]) -> String {
    let output = TestRunner { fail_gate: false }
        .git(
            dir,
            &args.iter().map(|x| (*x).into()).collect::<Vec<_>>(),
            &[],
        )
        .unwrap();
    assert!(
        output.success,
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap().trim().to_owned()
}
fn setup() -> (TempDir, GitMergeWorkspace, TopicId, String, String) {
    let temp = tempfile::tempdir().unwrap();
    let repo = temp.path().join("repo");
    std::fs::create_dir(&repo).unwrap();
    git(&repo, &["init"]);
    std::fs::write(repo.join("base"), "one\n").unwrap();
    git(&repo, &["add", "."]);
    git(&repo, &["commit", "-m", "base"]);
    let base = git(&repo, &["rev-parse", "HEAD"]);
    git(&repo, &["branch", "noko/integration/demo"]);
    std::fs::write(repo.join("feature"), "feature\n").unwrap();
    git(&repo, &["add", "."]);
    git(&repo, &["commit", "-m", "feature"]);
    let reviewed = git(&repo, &["rev-parse", "HEAD"]);
    let workspace = GitMergeWorkspace::new(
        repo,
        temp.path().join("scratch"),
        Arc::new(TestRunner { fail_gate: false }),
    )
    .unwrap();
    (
        temp,
        workspace,
        TopicId::new("topic:demo").unwrap(),
        base,
        reviewed,
    )
}
#[test]
fn merge_git_rebases_tests_and_updates_ref_without_hooks() {
    let (temp, workspace, topic, base, reviewed) = setup();
    use std::os::unix::fs::PermissionsExt;
    for name in [
        "post-checkout",
        "pre-rebase",
        "post-rewrite",
        "reference-transaction",
    ] {
        let hook = temp.path().join("repo/.git/hooks").join(name);
        std::fs::write(
            &hook,
            format!(
                "#!/bin/sh\ntouch \"{}\"\n",
                temp.path().join("hook-ran").display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(hook, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let Preparation::Ready(candidate) = workspace.prepare(&topic, &base, &reviewed).unwrap() else {
        panic!("expected candidate")
    };
    assert!(candidate.patch_matches_reviewed);
    assert!(
        workspace
            .compare_and_swap(&topic, &base, &candidate.candidate_sha)
            .unwrap()
    );
    assert!(
        workspace
            .is_ancestor(&candidate.candidate_sha, &workspace.tip(&topic).unwrap())
            .unwrap()
    );
    assert!(!temp.path().join("hook-ran").exists());
}

#[test]
fn mismatched_patch_does_not_leave_candidate_ref() {
    struct MismatchRunner(std::sync::atomic::AtomicUsize);
    impl SandboxRunner for MismatchRunner {
        fn git(&self, dir: &Path, args: &[String], stdin: &[u8]) -> Result<GitOutput, MergeError> {
            let mut output = TestRunner { fail_gate: false }.git(dir, args, stdin)?;
            if args.iter().any(|arg| arg == "patch-id") && output.success {
                let call = self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                output.stdout = format!("{call:040x} {}\n", "0".repeat(40)).into_bytes();
            }
            Ok(output)
        }

        fn test_gate(&self, dir: &Path) -> Result<GitOutput, MergeError> {
            TestRunner { fail_gate: false }.test_gate(dir)
        }
    }

    let (temp, _, topic, base, reviewed) = setup();
    let repo = temp.path().join("repo");
    let workspace = GitMergeWorkspace::new(
        repo.clone(),
        temp.path().join("scratch-mismatch"),
        Arc::new(MismatchRunner(std::sync::atomic::AtomicUsize::new(0))),
    )
    .unwrap();
    let Preparation::Ready(candidate) = workspace.prepare(&topic, &base, &reviewed).unwrap() else {
        panic!("expected candidate");
    };
    assert!(!candidate.patch_matches_reviewed);
    assert!(git(&repo, &["for-each-ref", "refs/noko/merge-candidates/"]).is_empty());
}
#[test]
fn merge_git_test_failure_is_reported() {
    let (temp, _, topic, base, reviewed) = setup();
    let workspace = GitMergeWorkspace::new(
        temp.path().join("repo"),
        temp.path().join("scratch2"),
        Arc::new(TestRunner { fail_gate: true }),
    )
    .unwrap();
    assert!(matches!(
        workspace.prepare(&topic, &base, &reviewed).unwrap(),
        Preparation::TestFailed(_)
    ));
}
#[test]
fn merge_git_conflict_is_reported() {
    let (temp, workspace, topic, base, _) = setup();
    let repo = temp.path().join("repo");
    git(&repo, &["checkout", "--detach", &base]);
    std::fs::write(repo.join("base"), "left\n").unwrap();
    git(&repo, &["commit", "-am", "left"]);
    let left = git(&repo, &["rev-parse", "HEAD"]);
    git(&repo, &["checkout", "--detach", &base]);
    std::fs::write(repo.join("base"), "right\n").unwrap();
    git(&repo, &["commit", "-am", "right"]);
    let right = git(&repo, &["rev-parse", "HEAD"]);
    assert!(matches!(
        workspace.prepare(&topic, &left, &right).unwrap(),
        Preparation::Conflict(_)
    ));
}

#[test]
fn merge_git_bundle_requires_advertised_reviewed_commit() {
    let (temp, workspace, _, _, reviewed) = setup();
    let repo = temp.path().join("repo");
    let bundle = temp.path().join("input.bundle");
    git(
        &repo,
        &["bundle", "create", bundle.to_str().unwrap(), "HEAD"],
    );
    workspace.validate_bundle(&bundle, &reviewed).unwrap();
    assert!(workspace.validate_bundle(&bundle, &"0".repeat(40)).is_err());
}

fn review_bundle(temp: &TempDir) -> std::path::PathBuf {
    let bundle = temp.path().join("review.bundle");
    if bundle.exists() {
        std::fs::remove_file(&bundle).unwrap();
    }
    git(
        &temp.path().join("repo"),
        &["bundle", "create", bundle.to_str().unwrap(), "HEAD"],
    );
    bundle
}

fn approved_task(
    temp: &TempDir,
    topic: &TopicId,
    reviewed: &str,
    max_merge_failures: u32,
) -> (
    Arc<noko_tasks::SqliteTaskStore>,
    noko_tasks::WorkItemId,
    u64,
) {
    use noko_clock::SystemClock;
    use noko_tasks::{SqliteTaskStore, TaskStore, TopicConfig, TopicKind, TopicSandboxCeiling};
    let store = Arc::new(
        SqliteTaskStore::open(
            &temp.path().canonicalize().unwrap().join("tasks.sqlite"),
            Arc::new(SystemClock),
        )
        .unwrap(),
    );
    store
        .create_topic(TopicConfig {
            id: topic.clone(),
            kind: TopicKind::General,
            memory_id: "topic-demo".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let (item, epoch) = approve_in_store(temp, &store, topic, reviewed, max_merge_failures);
    (store, item, epoch)
}

#[test]
fn red_recovery_requires_passing_sandbox_gate() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::TaskStore;
    let (temp, workspace, topic, base, reviewed) = setup();
    let (store, _, _) = approved_task(&temp, &topic, &reviewed, 3);
    let db = rusqlite::Connection::open(temp.path().join("tasks.sqlite")).unwrap();
    db.execute(
        "INSERT INTO integration_state(topic,red) VALUES(?1,1)",
        [topic.as_str()],
    )
    .unwrap();
    let failing = GitMergeWorkspace::new(
        temp.path().join("repo"),
        temp.path().join("failed-scratch"),
        Arc::new(TestRunner { fail_gate: true }),
    )
    .unwrap();
    let failed = DurableMergeIntegrator::new(store.clone(), Arc::new(failing), test_budget(), 1);
    assert!(!failed.recover_red(&topic).unwrap());
    assert!(store.integration_state(&topic).unwrap().unwrap().red);
    let successful =
        DurableMergeIntegrator::new(store.clone(), Arc::new(workspace), test_budget(), 1);
    assert!(successful.recover_red(&topic).unwrap());
    let state = store.integration_state(&topic).unwrap().unwrap();
    assert!(!state.red);
    assert_eq!(state.last_green_sha.as_deref(), Some(base.as_str()));
    assert!(successful.recover_red(&topic).is_err());
}

#[test]
fn orphan_cleanup_preserves_persisted_intent() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    let (temp, workspace, topic, base, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 3);
    let integrator = DurableMergeIntegrator::new(store, Arc::new(workspace), test_budget(), 1);
    let intent = integrator
        .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
        .unwrap()
        .unwrap();
    let repo = temp.path().join("repo");
    let orphan = format!("refs/noko/merge-candidates/{base}");
    git(&repo, &["update-ref", &orphan, &base]);
    let live_revert = format!(
        "refs/noko/regression-reverts/{}/{}/{}",
        item.0, epoch, intent.candidate_sha
    );
    let orphan_revert = format!(
        "refs/noko/regression-reverts/{}/{}/{}",
        item.0,
        epoch + 1,
        base
    );
    git(&repo, &["update-ref", &live_revert, &base]);
    git(&repo, &["update-ref", &orphan_revert, &base]);
    integrator.cleanup_orphan_candidates().unwrap();
    let refs = git(
        &repo,
        &[
            "for-each-ref",
            "--format=%(refname)",
            "refs/noko/merge-candidates/",
        ],
    );
    assert!(!refs.contains(&orphan));
    assert!(refs.contains(&intent.candidate_sha));
    let revert_refs = git(
        &repo,
        &[
            "for-each-ref",
            "--format=%(refname)",
            "refs/noko/regression-reverts/",
        ],
    );
    assert!(revert_refs.contains(&live_revert));
    assert!(!revert_refs.contains(&orphan_revert));
}

fn approve_in_store(
    temp: &TempDir,
    store: &Arc<noko_tasks::SqliteTaskStore>,
    topic: &TopicId,
    reviewed: &str,
    max_merge_failures: u32,
) -> (noko_tasks::WorkItemId, u64) {
    use noko_tasks::{
        ClaimTaskRequest, CreateWorkItem, KanbanStatus, ReviewVerdict, TaskScheduling, TaskStore,
        WorkItemKind,
    };
    let parent = store
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "topic".into(),
                parent: None,
                status: KanbanStatus::Todo,
            },
            topic,
        )
        .unwrap();
    let item = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "task".into(),
            parent: Some(parent.id),
            status: KanbanStatus::Todo,
        })
        .unwrap();
    store
        .configure_task(
            &item.id,
            TaskScheduling {
                topic: topic.clone(),
                repo_id: "repo".into(),
                category: "test".into(),
                priority: 1,
                depends_on: vec![],
                conflict_zones: vec![],
                approved: true,
                max_attempts: 3,
                max_merge_failures,
            },
        )
        .unwrap();
    let claim = store
        .claim_next_task(ClaimTaskRequest {
            topic: topic.clone(),
            drone_id: "worker".into(),
            primary_categories: vec!["test".into()],
            fallback_categories: vec![],
            current_slots: 1,
            integration_red: false,
            tasks_submitted: 0,
            retire_after_tasks: 5,
            tasks_completed: 0,
            max_tasks: 5,
            token_budget_exhausted: false,
            leased_until_ms: i64::MAX,
        })
        .unwrap()
        .unwrap();
    let epoch = claim.lease.attempt_epoch;
    store.mark_dispatched(&item.id, "worker", epoch).unwrap();
    let repo = temp.path().join("repo");
    let reference = format!("refs/heads/proof-{}", uuid::Uuid::now_v7());
    git(&repo, &["update-ref", &reference, reviewed]);
    let bundle = temp
        .path()
        .join(format!("proof-{}.bundle", uuid::Uuid::now_v7()));
    git(
        &repo,
        &["bundle", "create", bundle.to_str().unwrap(), &reference],
    );
    let proof = noko_tasks::validate_git_bundle_delta(
        &bundle,
        reviewed,
        &repo,
        &std::env::temp_dir(),
        &item.id,
        epoch,
    )
    .unwrap();
    store
        .submit_for_review(&item.id, "worker", epoch, proof)
        .unwrap();
    store
        .claim_next_review(topic, "reviewer", i64::MAX)
        .unwrap()
        .unwrap();
    store
        .record_review_outcome(
            &item.id,
            epoch,
            "reviewer",
            ReviewVerdict {
                passed: true,
                diff_within_zones: true,
                writes_workspace: false,
            },
        )
        .unwrap();
    (item.id, epoch)
}

#[test]
fn merge_git_recovers_after_ref_update_without_merging_twice() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, TaskStore};
    let (temp, workspace, topic, base, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let workspace = Arc::new(workspace);
    let integrator =
        DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
    let intent = integrator
        .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
        .unwrap()
        .unwrap();
    let repo = temp.path().join("repo");
    let candidate_ref = format!("refs/noko/merge-candidates/{}", intent.candidate_sha);
    assert_eq!(
        git(&repo, &["rev-parse", "--verify", &candidate_ref]),
        intent.candidate_sha
    );
    assert!(
        workspace
            .compare_and_swap(&topic, &base, &intent.candidate_sha)
            .unwrap()
    );
    // Simulate a crash after candidate-ref cleanup but before the store update.
    workspace
        .cleanup_landed_candidate(&intent.candidate_sha)
        .unwrap();
    integrator.commit_merge(&intent).unwrap();
    let output = TestRunner { fail_gate: false }
        .git(
            &repo,
            &["rev-parse".into(), "--verify".into(), candidate_ref],
            &[],
        )
        .unwrap();
    assert!(!output.success);
    assert_eq!(workspace.tip(&topic).unwrap(), intent.candidate_sha);
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::Done
    );
}

#[tokio::test]
async fn async_bundle_merge_prepares_and_commits_reviewed_task() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, TaskStore};

    let (temp, workspace, topic, _, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let integrator =
        DurableMergeIntegrator::new(store.clone(), Arc::new(workspace), test_budget(), 1);
    let intent = integrator
        .prepare_bundle_merge_async(&topic, &item, epoch, &review_bundle(&temp))
        .await
        .unwrap()
        .unwrap();
    integrator.commit_merge(&intent).unwrap();
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::Done
    );
}

#[test]
fn integrator_rejects_bundle_without_reviewed_commit() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, TaskStore};
    let (temp, workspace, topic, base, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let repo = temp.path().join("repo");
    git(&repo, &["checkout", "--detach", &base]);
    let bundle = review_bundle(&temp);
    let integrator =
        DurableMergeIntegrator::new(store.clone(), Arc::new(workspace), test_budget(), 1);
    assert!(
        integrator
            .prepare_bundle_merge(&topic, &item, epoch, &bundle)
            .is_err()
    );
    assert!(store.get_merge_intent(&topic).unwrap().is_none());
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::ApprovedForMerge
    );
}

#[test]
fn merge_git_already_contained_review_is_done() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, TaskStore};
    let (temp, workspace, topic, _, reviewed) = setup();
    git(
        &temp.path().join("repo"),
        &["update-ref", "refs/heads/noko/integration/demo", &reviewed],
    );
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let integrator =
        DurableMergeIntegrator::new(store.clone(), Arc::new(workspace), test_budget(), 1);
    assert!(
        integrator
            .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
            .unwrap()
            .is_none()
    );
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::Done
    );
}

#[test]
fn merge_git_recovers_contained_intent_after_restart() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, MergeIntentRecord, TaskStore};
    let (temp, workspace, topic, _, reviewed) = setup();
    git(
        &temp.path().join("repo"),
        &["update-ref", "refs/heads/noko/integration/demo", &reviewed],
    );
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    store
        .record_merge_intent(MergeIntentRecord {
            item,
            epoch,
            topic: topic.clone(),
            base_sha: reviewed.clone(),
            candidate_sha: reviewed,
            patch_matches_reviewed: true,
        })
        .unwrap();
    let restarted =
        DurableMergeIntegrator::new(store.clone(), Arc::new(workspace), test_budget(), 1);
    assert!(
        restarted
            .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
            .unwrap()
            .is_none()
    );
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::Done
    );
    assert!(store.get_merge_intent(&topic).unwrap().is_none());
}

#[test]
fn merge_git_recovers_intent_before_ref_update_once() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, TaskStore};
    let (temp, workspace, topic, base, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let workspace = Arc::new(workspace);
    let original = DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
    original
        .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
        .unwrap()
        .unwrap();
    drop(original);
    assert_eq!(workspace.tip(&topic).unwrap(), base);
    let intent = store.get_merge_intent(&topic).unwrap().unwrap();
    let recovered = DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
    recovered.commit_merge(&intent).unwrap();
    assert_eq!(workspace.tip(&topic).unwrap(), intent.candidate_sha);
    assert!(recovered.commit_merge(&intent).is_err());
    assert_eq!(workspace.tip(&topic).unwrap(), intent.candidate_sha);
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::Done
    );
}

#[test]
fn merge_git_integrator_records_gate_failure() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, TaskStore};
    let (temp, _, topic, base, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let workspace = Arc::new(
        GitMergeWorkspace::new(
            temp.path().join("repo"),
            temp.path().join("scratch2"),
            Arc::new(TestRunner { fail_gate: true }),
        )
        .unwrap(),
    );
    let integrator =
        DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
    assert!(
        integrator
            .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
            .unwrap()
            .is_none()
    );
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::Todo
    );
    assert_eq!(workspace.tip(&topic).unwrap(), base);
}

#[test]
fn merge_git_integrator_blocks_on_conflict() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, TaskStore};
    let (temp, workspace, topic, base, _) = setup();
    let repo = temp.path().join("repo");
    git(&repo, &["checkout", "--detach", &base]);
    std::fs::write(repo.join("base"), "left\n").unwrap();
    git(&repo, &["commit", "-am", "left"]);
    let left = git(&repo, &["rev-parse", "HEAD"]);
    git(
        &repo,
        &["update-ref", "refs/heads/noko/integration/demo", &left],
    );
    git(&repo, &["checkout", "--detach", &base]);
    std::fs::write(repo.join("base"), "right\n").unwrap();
    git(&repo, &["commit", "-am", "right"]);
    let right = git(&repo, &["rev-parse", "HEAD"]);
    let (store, item, epoch) = approved_task(&temp, &topic, &right, 1);
    let workspace = Arc::new(workspace);
    let integrator =
        DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
    assert!(
        integrator
            .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
            .unwrap()
            .is_none()
    );
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::Blocked
    );
    assert_eq!(workspace.tip(&topic).unwrap(), left);
}

#[test]
fn merge_git_cancelled_intent_cannot_move_ref_or_block_topic() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, TaskStore};
    let (temp, workspace, topic, base, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let workspace = Arc::new(workspace);
    let integrator =
        DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
    let intent = integrator
        .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
        .unwrap()
        .unwrap();
    let current = store.get_item(&item).unwrap().unwrap();
    assert!(
        store
            .set_status(&item, KanbanStatus::Cancelled, current.revision)
            .is_err()
    );
    assert_eq!(
        integrator.cancel_merge(&topic, &item, epoch).unwrap(),
        KanbanStatus::Cancelled
    );
    assert!(integrator.commit_merge(&intent).is_err());
    assert_eq!(workspace.tip(&topic).unwrap(), base);
    assert!(store.get_merge_intent(&topic).unwrap().is_none());
    let candidate_ref = format!("refs/noko/merge-candidates/{}", intent.candidate_sha);
    let ref_check = TestRunner { fail_gate: false }
        .git(
            &temp.path().join("repo"),
            &["rev-parse".into(), "--verify".into(), candidate_ref],
            &[],
        )
        .unwrap();
    assert!(!ref_check.success);
    // A new task can persist an intent on the same topic.
    let (second_item, second_epoch) = approve_in_store(&temp, &store, &topic, &reviewed, 2);
    assert!(
        integrator
            .prepare_bundle_merge(&topic, &second_item, second_epoch, &review_bundle(&temp))
            .unwrap()
            .is_some()
    );
}

#[test]
fn merge_git_cancel_recovers_landed_candidate() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, TaskStore};
    let (temp, workspace, topic, base, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let workspace = Arc::new(workspace);
    let integrator =
        DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
    let intent = integrator
        .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
        .unwrap()
        .unwrap();
    assert!(
        workspace
            .compare_and_swap(&topic, &base, &intent.candidate_sha)
            .unwrap()
    );
    assert_eq!(
        integrator.cancel_merge(&topic, &item, epoch).unwrap(),
        KanbanStatus::Done
    );
    assert_eq!(workspace.tip(&topic).unwrap(), intent.candidate_sha);
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::Done
    );
    assert!(store.get_merge_intent(&topic).unwrap().is_none());
}

#[test]
fn merge_git_patch_mismatch_requires_new_review() {
    use noko_orchestrator::merge_queue::{
        DurableMergeIntegrator, IntegrationLock, PreparedCandidate,
    };
    use noko_tasks::{KanbanStatus, TaskStore};

    struct Mismatched(GitMergeWorkspace);
    impl MergeWorkspace for Mismatched {
        fn validate_bundle(&self, bundle: &Path, reviewed: &str) -> Result<(), MergeError> {
            self.0.validate_bundle(bundle, reviewed)
        }
        fn lock(&self, topic: &TopicId) -> Result<Box<dyn IntegrationLock>, MergeError> {
            self.0.lock(topic)
        }
        fn lock_candidates(&self) -> Result<Box<dyn IntegrationLock>, MergeError> {
            self.0.lock_candidates()
        }
        fn tip(&self, topic: &TopicId) -> Result<String, MergeError> {
            self.0.tip(topic)
        }
        fn prepare(
            &self,
            topic: &TopicId,
            base: &str,
            reviewed: &str,
        ) -> Result<Preparation, MergeError> {
            let Preparation::Ready(candidate) = self.0.prepare(topic, base, reviewed)? else {
                panic!("expected candidate")
            };
            Ok(Preparation::Ready(PreparedCandidate {
                patch_matches_reviewed: false,
                ..candidate
            }))
        }
        fn is_ancestor(&self, ancestor: &str, descendant: &str) -> Result<bool, MergeError> {
            self.0.is_ancestor(ancestor, descendant)
        }
        fn compare_and_swap(
            &self,
            topic: &TopicId,
            expected: &str,
            candidate: &str,
        ) -> Result<bool, MergeError> {
            self.0.compare_and_swap(topic, expected, candidate)
        }
    }
    let (temp, workspace, topic, base, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let workspace = Arc::new(Mismatched(workspace));
    let integrator =
        DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
    assert!(matches!(
        integrator.prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp)),
        Err(MergeError::PatchMismatch)
    ));
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::PendingReview
    );
    assert!(store.reviewed_sha(&item, epoch).is_err());
    assert!(store.get_merge_intent(&topic).unwrap().is_none());
    assert_eq!(workspace.tip(&topic).unwrap(), base);
}

#[test]
fn regression_recovery_finishes_after_revert_ref_update() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, MergeOutcome, TaskStore};
    let (temp, workspace, topic, base, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let workspace = Arc::new(workspace);
    let integrator =
        DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
    let intent = integrator
        .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
        .unwrap()
        .unwrap();
    assert!(
        workspace
            .compare_and_swap(&topic, &base, &intent.candidate_sha)
            .unwrap()
    );
    store
        .record_merge_outcome(
            &item,
            epoch,
            MergeOutcome::Merged {
                new_tip_sha: intent.candidate_sha.clone(),
            },
        )
        .unwrap();
    let revert = workspace
        .regression_revert(&base, &intent.candidate_sha, &item, epoch)
        .unwrap();
    assert!(
        workspace
            .compare_and_swap(&topic, &intent.candidate_sha, &revert)
            .unwrap()
    );
    let orphan = format!("refs/noko/merge-candidates/{base}");
    git(&temp.path().join("repo"), &["update-ref", &orphan, &base]);
    drop(integrator);
    let recovered = DurableMergeIntegrator::new(store.clone(), workspace.clone(), test_budget(), 1);
    assert!(recovered.startup_recovery(&topic).unwrap());
    assert!(git(&temp.path().join("repo"), &["for-each-ref", &orphan]).is_empty());
    assert_eq!(workspace.tip(&topic).unwrap(), revert);
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::Todo
    );
    assert!(!store.integration_state(&topic).unwrap().unwrap().red);
    assert!(store.get_merge_intent(&topic).unwrap().is_none());
    assert!(
        git(
            &temp.path().join("repo"),
            &["for-each-ref", "refs/noko/regression-reverts/"]
        )
        .is_empty()
    );
}

#[test]
fn failed_post_merge_gate_reverts_and_marks_integration_red() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::{KanbanStatus, MergeOutcome, TaskStore};
    let (temp, workspace, topic, base, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 2);
    let preparer =
        DurableMergeIntegrator::new(store.clone(), Arc::new(workspace), test_budget(), 1);
    let intent = preparer
        .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
        .unwrap()
        .unwrap();
    let failing = Arc::new(
        GitMergeWorkspace::new(
            temp.path().join("repo"),
            temp.path().join("scratch"),
            Arc::new(TestRunner { fail_gate: true }),
        )
        .unwrap(),
    );
    let integrator = DurableMergeIntegrator::new(store.clone(), failing.clone(), test_budget(), 1);
    let MergeOutcome::RegressionFailed { revert_sha } = integrator.commit_merge(&intent).unwrap()
    else {
        panic!("expected regression failure")
    };
    assert_eq!(failing.tip(&topic).unwrap(), revert_sha);
    assert_eq!(
        git(
            &temp.path().join("repo"),
            &["rev-parse", &format!("{revert_sha}^{{tree}}")]
        ),
        git(
            &temp.path().join("repo"),
            &["rev-parse", &format!("{base}^{{tree}}")]
        )
    );
    assert!(store.integration_state(&topic).unwrap().unwrap().red);
    assert!(
        git(
            &temp.path().join("repo"),
            &["for-each-ref", "refs/noko/regression-reverts/"]
        )
        .is_empty()
    );
    assert_eq!(
        store.get_item(&item).unwrap().unwrap().status,
        KanbanStatus::Todo
    );
}

#[test]
fn stopped_shared_budget_prevents_merge_preparation() {
    use noko_orchestrator::merge_queue::DurableMergeIntegrator;
    use noko_tasks::TaskStore;
    let (temp, workspace, topic, _, reviewed) = setup();
    let (store, item, epoch) = approved_task(&temp, &topic, &reviewed, 3);
    let coordinator =
        autonomy::coordinator(&temp.path().join("budget.sqlite"), store.clone(), item);
    let integrator = DurableMergeIntegrator::new(
        store.clone(),
        Arc::new(workspace),
        coordinator.autonomy_budget(),
        1,
    );
    coordinator.autonomy_budget().stop().unwrap();
    let error = integrator
        .prepare_bundle_merge(&topic, &item, epoch, &review_bundle(&temp))
        .unwrap_err();
    assert!(error.to_string().contains("autonomy stopped"));
    assert!(store.get_merge_intent(&topic).unwrap().is_none());
    assert!(
        git(
            &temp.path().join("repo"),
            &["for-each-ref", "refs/noko/merge-candidates/"]
        )
        .is_empty()
    );
}

fn test_budget() -> noko_orchestrator::discovery::AutonomyBudget {
    let state = noko_orchestrator::discovery::DiscoveryState::open(
        std::path::Path::new(":memory:"),
        1_000_000,
    )
    .unwrap();
    noko_orchestrator::discovery::AutonomyBudget::new(std::sync::Arc::new(state))
}
