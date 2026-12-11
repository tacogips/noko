//! Git operations backed by a host-supplied sandbox process runner.
pub mod sandbox;

use super::{IntegrationLock, MergeError, MergeWorkspace, Preparation, PreparedCandidate};
use noko_flock::{LockFile, LockMode};
use noko_tasks::{TopicId, WorkItemId};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};
use uuid::Uuid;

/// Output from one sandboxed Git operation.
pub struct GitOutput {
    pub success: bool,
    pub exit_code: i32,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}
/// Executes Git and the configured test gate inside the host's sandbox.
/// Implementations must clear inherited environment, disable hooks, external
/// filters and Git configuration injection, and confine untrusted execution.
pub trait SandboxRunner: Send + Sync {
    fn git(&self, directory: &Path, args: &[String], stdin: &[u8])
    -> Result<GitOutput, MergeError>;
    fn test_gate(&self, directory: &Path) -> Result<GitOutput, MergeError>;
}
/// Git-backed merge workspace. The repository and scratch directory must be
/// exclusively controlled by the host; no working tree is checked out in place.
pub struct GitMergeWorkspace {
    repo: PathBuf,
    scratch: PathBuf,
    runner: Arc<dyn SandboxRunner>,
}
impl IntegrationLock for LockFile {}
impl GitMergeWorkspace {
    pub fn new(
        repo: PathBuf,
        scratch: PathBuf,
        runner: Arc<dyn SandboxRunner>,
    ) -> Result<Self, MergeError> {
        if !repo.is_absolute() || !scratch.is_absolute() {
            return Err(MergeError::Workspace("paths must be absolute".into()));
        }
        std::fs::create_dir_all(&scratch).map_err(|e| MergeError::Workspace(e.to_string()))?;
        Ok(Self {
            repo,
            scratch,
            runner,
        })
    }
    fn run(&self, dir: &Path, args: &[&str], input: &[u8]) -> Result<GitOutput, MergeError> {
        let scan = vec![
            "-c".into(),
            "core.hooksPath=/dev/null".into(),
            "config".into(),
            "--null".into(),
            "--get-regexp".into(),
            r"^filter\.".into(),
        ];
        let config = self.runner.git(dir, &scan, &[])?;
        if !matches!(config.exit_code, 0 | 1) {
            return Err(MergeError::Workspace("cannot inspect Git filters".into()));
        }
        let mut names = std::collections::BTreeSet::new();
        for entry in config
            .stdout
            .split(|b| *b == 0)
            .filter(|entry| !entry.is_empty())
        {
            let key = entry.split(|b| *b == b'\n').next().unwrap_or_default();
            let key = std::str::from_utf8(key)
                .map_err(|_| MergeError::Workspace("invalid Git filter key".into()))?;
            let name = key
                .strip_prefix("filter.")
                .and_then(|s| s.rsplit_once('.'))
                .map(|(name, _)| name)
                .ok_or_else(|| MergeError::Workspace("invalid Git filter configuration".into()))?;
            names.insert(name.to_owned());
        }
        let mut protected = vec![
            "-c".to_owned(),
            "core.hooksPath=/dev/null".to_owned(),
            "-c".to_owned(),
            "core.fsmonitor=false".to_owned(),
        ];
        for name in names {
            for (setting, value) in [
                ("clean", ""),
                ("smudge", ""),
                ("process", ""),
                ("required", "false"),
            ] {
                protected.push("-c".to_owned());
                protected.push(format!("filter.{name}.{setting}={value}"));
            }
        }
        protected.extend(args.iter().map(|s| (*s).to_owned()));
        self.runner.git(dir, &protected, input)
    }
    fn checked(&self, dir: &Path, args: &[&str], input: &[u8]) -> Result<Vec<u8>, MergeError> {
        let out = self.run(dir, args, input)?;
        if !out.success {
            return Err(MergeError::Workspace(
                String::from_utf8_lossy(&out.stderr).into_owned(),
            ));
        }
        Ok(out.stdout)
    }
    fn text(bytes: Vec<u8>) -> Result<String, MergeError> {
        String::from_utf8(bytes)
            .map(|s| s.trim().to_owned())
            .map_err(|e| MergeError::Workspace(e.to_string()))
    }
    fn branch(topic: &TopicId) -> String {
        format!("refs/heads/noko/integration/{}", &topic.as_str()[6..])
    }
    fn sha(value: &str) -> Result<(), MergeError> {
        if !matches!(value.len(), 40 | 64) || !value.bytes().all(|c| c.is_ascii_hexdigit()) {
            return Err(MergeError::Workspace("invalid object id".into()));
        }
        Ok(())
    }
    /// Verify a bundle and import its objects only after the advertised head is checked.
    pub fn validate_bundle(&self, bundle: &Path, reviewed: &str) -> Result<(), MergeError> {
        Self::sha(reviewed)?;
        const MAX_BUNDLE_BYTES: u64 = 256 * 1024 * 1024;
        let quarantine = self.scratch.join(format!("bundle-{}", Uuid::now_v7()));
        std::fs::create_dir(&quarantine).map_err(|e| MergeError::Workspace(e.to_string()))?;
        let result = (|| {
            use std::io::Read;
            let mut source =
                std::fs::File::open(bundle).map_err(|e| MergeError::Workspace(e.to_string()))?;
            let snapshot = quarantine.join("input.bundle");
            let mut target = std::fs::File::create(&snapshot)
                .map_err(|e| MergeError::Workspace(e.to_string()))?;
            let size = std::io::copy(&mut source.by_ref().take(MAX_BUNDLE_BYTES + 1), &mut target)
                .map_err(|e| MergeError::Workspace(e.to_string()))?;
            if size > MAX_BUNDLE_BYTES {
                return Err(MergeError::Workspace("bundle exceeds size limit".into()));
            }
            drop(target);
            let path = snapshot
                .to_str()
                .ok_or_else(|| MergeError::Workspace("non-UTF-8 bundle path".into()))?;
            let repo = self
                .repo
                .to_str()
                .ok_or_else(|| MergeError::Workspace("non-UTF-8 repository path".into()))?;
            let clone = quarantine.join("base.git");
            let clone_path = clone
                .to_str()
                .ok_or_else(|| MergeError::Workspace("non-UTF-8 quarantine path".into()))?;
            self.checked(
                &quarantine,
                &["clone", "--bare", "--no-hardlinks", "--", repo, clone_path],
                &[],
            )?;
            self.checked(&clone, &["bundle", "verify", path], &[])?;
            let heads = Self::text(self.checked(&clone, &["bundle", "list-heads", path], &[])?)?;
            if !heads
                .lines()
                .any(|line| line.split_whitespace().next() == Some(reviewed))
            {
                return Err(MergeError::Workspace(
                    "bundle does not advertise reviewed commit".into(),
                ));
            }
            self.checked(&clone, &["bundle", "unbundle", path], &[])?;
            self.checked(
                &clone,
                &["cat-file", "-e", &format!("{reviewed}^{{commit}}")],
                &[],
            )?;
            self.checked(&clone, &["fsck", "--strict", "--no-reflogs", reviewed], &[])?;
            self.checked(&self.repo, &["bundle", "unbundle", path], &[])?;
            Ok(())
        })();
        let cleanup =
            std::fs::remove_dir_all(&quarantine).map_err(|e| MergeError::Workspace(e.to_string()));
        match (result, cleanup) {
            (Err(e), _) | (Ok(()), Err(e)) => Err(e),
            (Ok(()), Ok(())) => Ok(()),
        }
    }
    fn patch_id(&self, dir: &Path, base: &str, head: &str) -> Result<String, MergeError> {
        let diff = self.checked(
            dir,
            &[
                "diff",
                "--binary",
                "--no-ext-diff",
                "--no-textconv",
                base,
                head,
            ],
            &[],
        )?;
        let id = Self::text(self.checked(dir, &["patch-id", "--stable"], &diff)?)?;
        id.split_whitespace()
            .next()
            .map(str::to_owned)
            .ok_or_else(|| MergeError::Workspace("empty patch".into()))
    }
}
impl MergeWorkspace for GitMergeWorkspace {
    fn pending_regression_revert(
        &self,
        base: &str,
        candidate: &str,
        item: &WorkItemId,
        epoch: u64,
    ) -> Result<Option<String>, MergeError> {
        Self::sha(base)?;
        Self::sha(candidate)?;
        let reference = format!(
            "refs/noko/regression-reverts/{}/{epoch}/{candidate}",
            item.0
        );
        let found = self.run(
            &self.repo,
            &["rev-parse", "--verify", "--quiet", &reference],
            &[],
        )?;
        if !found.success {
            return if found.exit_code == 1 {
                Ok(None)
            } else {
                Err(MergeError::Workspace(
                    "cannot read regression revert ref".into(),
                ))
            };
        }
        let revert = Self::text(found.stdout)?;
        Self::sha(&revert)?;
        let parent =
            Self::text(self.checked(&self.repo, &["show", "-s", "--format=%P", &revert], &[])?)?;
        let revert_tree = Self::text(self.checked(
            &self.repo,
            &["rev-parse", &format!("{revert}^{{tree}}")],
            &[],
        )?)?;
        let base_tree = Self::text(self.checked(
            &self.repo,
            &["rev-parse", &format!("{base}^{{tree}}")],
            &[],
        )?)?;
        if parent != candidate || revert_tree != base_tree {
            return Err(MergeError::Workspace(
                "invalid regression revert ref".into(),
            ));
        }
        Ok(Some(revert))
    }
    fn regression_revert(
        &self,
        base: &str,
        candidate: &str,
        item: &WorkItemId,
        epoch: u64,
    ) -> Result<String, MergeError> {
        if let Some(revert) = self.pending_regression_revert(base, candidate, item, epoch)? {
            return Ok(revert);
        }
        let tree = format!("{base}^{{tree}}");
        let revert = Self::text(self.checked(
            &self.repo,
            &[
                "-c",
                "user.name=Noko",
                "-c",
                "user.email=noko@example.invalid",
                "commit-tree",
                &tree,
                "-p",
                candidate,
                "-m",
                "Revert failed integration",
            ],
            &[],
        )?)?;
        Self::sha(&revert)?;
        let reference = format!(
            "refs/noko/regression-reverts/{}/{epoch}/{candidate}",
            item.0
        );
        self.checked(&self.repo, &["update-ref", &reference, &revert], &[])?;
        Ok(revert)
    }
    fn validate_bundle(&self, bundle: &Path, reviewed: &str) -> Result<(), MergeError> {
        GitMergeWorkspace::validate_bundle(self, bundle, reviewed)
    }
    fn lock(&self, topic: &TopicId) -> Result<Box<dyn IntegrationLock>, MergeError> {
        let common =
            Self::text(self.checked(&self.repo, &["rev-parse", "--git-common-dir"], &[])?)?;
        let common = PathBuf::from(common);
        let common = if common.is_absolute() {
            common
        } else {
            self.repo.join(common)
        };
        let lock_dir = common.join("noko-integration-locks");
        std::fs::create_dir_all(&lock_dir).map_err(|e| MergeError::Workspace(e.to_string()))?;
        let lock = LockFile::open(&lock_dir.join(format!("{}.lock", &topic.as_str()[6..])))
            .map_err(|e| MergeError::Workspace(e.to_string()))?;
        lock.lock(LockMode::Exclusive)
            .map_err(|e| MergeError::Workspace(e.to_string()))?;
        Ok(Box::new(lock))
    }
    fn lock_candidates(&self) -> Result<Box<dyn IntegrationLock>, MergeError> {
        let common =
            Self::text(self.checked(&self.repo, &["rev-parse", "--git-common-dir"], &[])?)?;
        let common = PathBuf::from(common);
        let common = if common.is_absolute() {
            common
        } else {
            self.repo.join(common)
        };
        let lock_dir = common.join("noko-integration-locks");
        std::fs::create_dir_all(&lock_dir).map_err(|e| MergeError::Workspace(e.to_string()))?;
        let lock = LockFile::open(&lock_dir.join("candidates.lock"))
            .map_err(|e| MergeError::Workspace(e.to_string()))?;
        lock.lock(LockMode::Exclusive)
            .map_err(|e| MergeError::Workspace(e.to_string()))?;
        Ok(Box::new(lock))
    }
    fn cleanup_orphan_candidates(&self, retained: &[String]) -> Result<(), MergeError> {
        let refs = Self::text(self.checked(
            &self.repo,
            &[
                "for-each-ref",
                "--format=%(refname)",
                "refs/noko/merge-candidates/",
            ],
            &[],
        )?)?;
        for name in refs.lines() {
            let sha = name
                .strip_prefix("refs/noko/merge-candidates/")
                .ok_or_else(|| MergeError::Workspace("invalid candidate ref".into()))?;
            Self::sha(sha)?;
            if !retained.iter().any(|saved| saved == sha) {
                self.cleanup_landed_candidate(sha)?;
            }
        }
        Ok(())
    }
    fn cleanup_orphan_reverts(&self, retained: &[String]) -> Result<(), MergeError> {
        let refs = Self::text(self.checked(
            &self.repo,
            &[
                "for-each-ref",
                "--format=%(refname) %(objectname)",
                "refs/noko/regression-reverts/",
            ],
            &[],
        )?)?;
        for line in refs.lines() {
            let (name, sha) = line
                .split_once(' ')
                .ok_or_else(|| MergeError::Workspace("invalid revert ref".into()))?;
            Self::sha(sha)?;
            if !retained.iter().any(|saved| saved == name) {
                self.checked(&self.repo, &["update-ref", "-d", name, sha], &[])?;
            }
        }
        Ok(())
    }
    fn tip(&self, topic: &TopicId) -> Result<String, MergeError> {
        Self::text(self.checked(
            &self.repo,
            &["rev-parse", "--verify", &Self::branch(topic)],
            &[],
        )?)
    }
    fn prepare(
        &self,
        _topic: &TopicId,
        base: &str,
        reviewed: &str,
    ) -> Result<Preparation, MergeError> {
        Self::sha(base)?;
        Self::sha(reviewed)?;
        let original_base =
            Self::text(self.checked(&self.repo, &["merge-base", base, reviewed], &[])?)?;
        let original_patch = self.patch_id(&self.repo, &original_base, reviewed)?;
        let worktree = self.scratch.join(Uuid::now_v7().to_string());
        let path = worktree
            .to_str()
            .ok_or_else(|| MergeError::Workspace("non-UTF-8 scratch path".into()))?;
        self.checked(
            &self.repo,
            &["worktree", "add", "--detach", path, reviewed],
            &[],
        )?;
        let result = (|| {
            let rebase = self.run(
                &worktree,
                &["rebase", "--onto", base, &original_base, reviewed],
                &[],
            )?;
            if !rebase.success {
                return Ok(Preparation::Conflict(
                    String::from_utf8_lossy(&rebase.stderr).into_owned(),
                ));
            }
            let candidate = Self::text(self.checked(&worktree, &["rev-parse", "HEAD"], &[])?)?;
            let candidate_patch = self.patch_id(&worktree, base, &candidate)?;
            let test = self.runner.test_gate(&worktree)?;
            if !test.success {
                return Ok(Preparation::TestFailed(
                    String::from_utf8_lossy(&test.stderr).into_owned(),
                ));
            }
            // Only retain candidates eligible for an intent. A mismatched patch
            // will be sent back for review and must not leave an orphan ref.
            if original_patch == candidate_patch {
                self.checked(
                    &self.repo,
                    &[
                        "update-ref",
                        &format!("refs/noko/merge-candidates/{candidate}"),
                        &candidate,
                    ],
                    &[],
                )?;
            }
            Ok(Preparation::Ready(PreparedCandidate {
                candidate_sha: candidate,
                patch_matches_reviewed: original_patch == candidate_patch,
            }))
        })();
        let cleanup = self.checked(&self.repo, &["worktree", "remove", "--force", path], &[]);
        match (result, cleanup) {
            (Err(e), _) | (Ok(_), Err(e)) => Err(e),
            (Ok(value), Ok(_)) => Ok(value),
        }
    }
    fn is_ancestor(&self, ancestor: &str, descendant: &str) -> Result<bool, MergeError> {
        Self::sha(ancestor)?;
        Self::sha(descendant)?;
        let output = self.run(
            &self.repo,
            &["merge-base", "--is-ancestor", ancestor, descendant],
            &[],
        )?;
        match output.exit_code {
            0 => Ok(true),
            1 => Ok(false),
            _ => Err(MergeError::Workspace(
                String::from_utf8_lossy(&output.stderr).into_owned(),
            )),
        }
    }
    fn verify_integration(&self, tip: &str) -> Result<bool, MergeError> {
        Self::sha(tip)?;
        let worktree = self.scratch.join(Uuid::now_v7().to_string());
        let path = worktree
            .to_str()
            .ok_or_else(|| MergeError::Workspace("non-UTF-8 scratch path".into()))?;
        self.checked(&self.repo, &["worktree", "add", "--detach", path, tip], &[])?;
        let result = self
            .runner
            .test_gate(&worktree)
            .map(|output| output.success);
        let cleanup = self.checked(&self.repo, &["worktree", "remove", "--force", path], &[]);
        match (result, cleanup) {
            (Err(error), _) | (Ok(_), Err(error)) => Err(error),
            (Ok(passed), Ok(_)) => Ok(passed),
        }
    }
    fn cleanup_landed_candidate(&self, candidate: &str) -> Result<(), MergeError> {
        Self::sha(candidate)?;
        let name = format!("refs/noko/merge-candidates/{candidate}");
        let deleted = self.run(&self.repo, &["update-ref", "-d", &name, candidate], &[])?;
        if deleted.success {
            return Ok(());
        }
        // A crash after deleting the ref but before recording the outcome must
        // permit a retry; do not mistake other Git errors for absence.
        let exists = self.run(&self.repo, &["show-ref", "--verify", "--quiet", &name], &[])?;
        if exists.exit_code == 1 {
            Ok(())
        } else {
            Err(MergeError::Workspace(
                String::from_utf8_lossy(&deleted.stderr).into_owned(),
            ))
        }
    }
    fn compare_and_swap(
        &self,
        topic: &TopicId,
        expected: &str,
        candidate: &str,
    ) -> Result<bool, MergeError> {
        Self::sha(expected)?;
        Self::sha(candidate)?;
        Ok(self
            .run(
                &self.repo,
                &["update-ref", &Self::branch(topic), candidate, expected],
                &[],
            )?
            .success)
    }
}
