use noko_orchestrator::{
    discovery::{
        CycleTokenAllowance, DiscoveryError, DiscoveryFinding, DiscoveryHost, FailureClass,
    },
    ids::DroneId,
    launcher::BoxFuture,
    task_pool::{DroneScopePolicy, IdleDrone, SchedulerError, TaskDroneHost},
};
use noko_tasks::{ClaimedWorkItem, TopicId, WorkItemId};
use std::{
    path::{Path, PathBuf},
    process::Command,
    sync::{Arc, Mutex},
};

pub fn git(repo: &Path, args: &[&str]) -> String {
    let output = Command::new("/usr/bin/git")
        .current_dir(repo)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", repo)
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
}

pub struct SyntheticHost {
    pub repo: PathBuf,
    pub worker: IdleDrone,
    pub accepted: Mutex<Option<(DroneId, WorkItemId, u64)>>,
    pub result: Mutex<Option<(PathBuf, String)>>,
}
impl SyntheticHost {
    pub fn new(repo: PathBuf, topic: TopicId) -> Self {
        Self {
            repo,
            worker: IdleDrone {
                policy: DroneScopePolicy {
                    drone_id: "018f0000-0000-7000-8000-000000000001".parse().unwrap(),
                    topic,
                    primary_categories: vec!["code".into()],
                    fallback_categories: vec![],
                    tasks_submitted: 0,
                    retire_after_tasks: 5,
                    max_tasks: 5,
                    token_budget_exhausted: false,
                },
                tasks_completed: 0,
                current_slots: 1,
                integration_red: false,
            },
            accepted: Mutex::new(None),
            result: Mutex::new(None),
        }
    }
}
impl TaskDroneHost for SyntheticHost {
    fn integration_base(&self) -> Result<PathBuf, SchedulerError> {
        Ok(self.repo.clone())
    }
    fn bundle_quarantine_root(&self) -> Result<PathBuf, SchedulerError> {
        Ok(std::env::temp_dir())
    }
    fn validate_review_bundle<'a>(
        &'a self,
        _: &'a Path,
        _: &'a str,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async { Ok(()) })
    }
    fn idle_drones<'a>(
        &'a self,
        _: &'a TopicId,
    ) -> BoxFuture<'a, Result<Vec<IdleDrone>, SchedulerError>> {
        Box::pin(async move {
            Ok(if self.accepted.lock().unwrap().is_none() {
                vec![self.worker.clone()]
            } else {
                vec![]
            })
        })
    }
    fn accepted<'a>(
        &'a self,
        drone: DroneId,
        item: &'a WorkItemId,
        epoch: u64,
    ) -> BoxFuture<'a, Result<bool, SchedulerError>> {
        Box::pin(async move { Ok(*self.accepted.lock().unwrap() == Some((drone, *item, epoch))) })
    }
    fn dispatch<'a>(
        &'a self,
        drone: DroneId,
        claim: &'a ClaimedWorkItem,
        token_limit: u64,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async move {
            assert!(token_limit > 0);
            let base = git(&self.repo, &["rev-parse", "HEAD"]);
            let worktree = self.repo.parent().unwrap().join("synthetic-worktree");
            git(
                &self.repo,
                &[
                    "worktree",
                    "add",
                    "--detach",
                    worktree.to_str().unwrap(),
                    &base,
                ],
            );
            std::fs::write(worktree.join("synthetic"), "synthetic execution\n").unwrap();
            git(&worktree, &["add", "synthetic"]);
            git(&worktree, &["commit", "-m", "synthetic execution"]);
            let head = git(&worktree, &["rev-parse", "HEAD"]);
            let bundle = self.repo.parent().unwrap().join("synthetic.bundle");
            git(
                &worktree,
                &[
                    "bundle",
                    "create",
                    bundle.to_str().unwrap(),
                    "HEAD",
                    &format!("^{base}"),
                ],
            );
            *self.result.lock().unwrap() = Some((bundle, head));
            *self.accepted.lock().unwrap() =
                Some((drone, claim.item.id, claim.lease.attempt_epoch));
            Ok(())
        })
    }
}
impl DiscoveryHost for SyntheticHost {
    fn discover<'a>(
        &'a self,
        _: &'a TopicId,
        allowance: Arc<CycleTokenAllowance>,
    ) -> BoxFuture<'a, Result<Vec<DiscoveryFinding>, DiscoveryError>> {
        Box::pin(async move {
            assert!(allowance.try_consume(1));
            Ok(vec![DiscoveryFinding {
                test_id: "synthetic-test".into(),
                spec_ref: Some("synthetic-spec".into()),
                failure_class: FailureClass::MissingTest,
                redacted_excerpt: "synthetic finding".into(),
            }])
        })
    }
    fn stalled_backlog<'a>(&'a self, _: &'a TopicId) -> BoxFuture<'a, Result<(), DiscoveryError>> {
        Box::pin(async { Ok(()) })
    }
}
