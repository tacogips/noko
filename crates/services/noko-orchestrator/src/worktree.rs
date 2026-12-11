//! Isolated worktrees for mutating drones, as required by EXT-09.
//!
//! Operations never check out, reset, or stash the user's working tree.
use noko_clock::{Clock, SystemClock};
use noko_flock::{LockFile, LockMode};
use noko_fsafe::Root;
use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
    time::Duration,
};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

/// Explicit child environment supplied by the caller.
pub type EnvMap = BTreeMap<String, String>;

/// Failure to validate a path or execute a Git operation.
#[derive(Debug, thiserror::Error)]
pub enum WorktreeError {
    #[error("invalid worktree input: {0}")]
    Invalid(String),
    #[error("filesystem error: {0}")]
    Io(#[from] std::io::Error),
    #[error("filesystem safety error: {0}")]
    Fsafe(#[from] noko_fsafe::FsafeError),
    #[error("lock error: {0}")]
    Lock(#[from] noko_flock::FlockError),
    #[error("process error: {0}")]
    Process(#[from] noko_procrun::ProcrunError),
    #[error("worktree lock acquisition timed out")]
    LockTimeout,
    #[error("git failed: {0}")]
    Git(String),
}

/// An isolated checkout and the commit from which it was created.
#[derive(Debug, Clone)]
pub struct WorktreeInfo {
    pub path: PathBuf,
    pub branch: String,
    pub base_commit: String,
    repo_root: PathBuf,
    expected: (PathBuf, String, String),
}
/// Reviewable branch and commits produced by a drone.
#[derive(Debug, Clone)]
pub struct FinalizeReport {
    pub commits: Vec<String>,
    pub branch: String,
}
/// Manages isolated worktrees under a pinned filesystem root.
pub struct WorktreeManager {
    git: PathBuf,
    root: Root,
    env: EnvMap,
    lock_timeout: Duration,
}
impl WorktreeManager {
    /// Construct with an absolute Git executable and the pinned worktrees directory.
    pub fn new(git: PathBuf, root: Root, env: EnvMap) -> Result<Self, WorktreeError> {
        if !git.is_absolute() || !env.contains_key("PATH") || !env.contains_key("HOME") {
            return Err(WorktreeError::Invalid(
                "absolute git path and PATH/HOME are required".into(),
            ));
        }
        Ok(Self {
            git,
            root,
            env,
            lock_timeout: Duration::from_secs(60),
        })
    }
    /// Override the maximum wait for a repository lock.
    #[must_use]
    pub fn with_lock_timeout(mut self, timeout: Duration) -> Self {
        self.lock_timeout = timeout;
        self
    }
    // The enumeration command is itself built with the same baseline protection.
    fn git_command(&self, dir: &Path, args: Vec<String>) -> CommandSpec {
        let mut spec = CommandSpec::new(&self.git);
        spec.args = vec![
            "-c".into(),
            "core.hooksPath=/dev/null".into(),
            "-c".into(),
            "core.fsmonitor=false".into(),
        ];
        let protect_diff = args
            .first()
            .is_some_and(|arg| matches!(arg.as_str(), "diff" | "show" | "log"));
        let mut args = args.into_iter();
        if let Some(command) = args.next() {
            spec.args.push(command);
            if protect_diff {
                spec.args
                    .extend(["--no-ext-diff".into(), "--no-textconv".into()]);
            }
        }
        spec.args.extend(args);
        spec.dir = Some(dir.to_path_buf());
        spec.inherit_env = false;
        spec.env = ["PATH", "HOME"]
            .into_iter()
            .map(|key| (key.to_owned(), self.env[key].clone()))
            .collect();
        spec.env.extend([
            (String::from("GIT_CONFIG_NOSYSTEM"), String::from("1")),
            (String::from("GIT_TERMINAL_PROMPT"), String::from("0")),
            (String::from("GIT_OPTIONAL_LOCKS"), String::from("0")),
        ]);
        spec.deadline = Some(SystemClock.now() + Duration::from_secs(60));
        spec
    }
    async fn git(&self, dir: &Path, args: Vec<String>) -> Result<Vec<u8>, WorktreeError> {
        let config = self.git_command(
            dir,
            vec![
                "config".into(),
                "--null".into(),
                "--get-regexp".into(),
                r"^filter\.".into(),
            ],
        );
        let output = SystemProcessRunner
            .run(config, CancellationToken::new())
            .await?;
        if output.signaled || output.truncated || !matches!(output.exit_code, 0 | 1) {
            return Err(WorktreeError::Git(
                String::from_utf8_lossy(&output.stderr).into_owned(),
            ));
        }
        let mut names = BTreeSet::new();
        for entry in output
            .stdout
            .split(|byte| *byte == 0)
            .filter(|entry| !entry.is_empty())
        {
            let key = entry
                .split(|byte| *byte == b'\n')
                .next()
                .unwrap_or_default();
            let key = std::str::from_utf8(key)
                .map_err(|_| WorktreeError::Invalid("non-UTF-8 filter configuration".into()))?;
            let Some((name, _)) = key
                .strip_prefix("filter.")
                .and_then(|key| key.rsplit_once('.'))
            else {
                return Err(WorktreeError::Invalid(
                    "invalid filter configuration".into(),
                ));
            };
            names.insert(name.to_owned());
        }
        let mut spec = self.git_command(dir, args);
        let mut count = 0;
        for name in names {
            for (key, value) in [
                ("clean", ""),
                ("smudge", ""),
                ("process", ""),
                ("required", "false"),
            ] {
                spec.env.push((
                    format!("GIT_CONFIG_KEY_{count}"),
                    format!("filter.{name}.{key}"),
                ));
                spec.env
                    .push((format!("GIT_CONFIG_VALUE_{count}"), value.into()));
                count += 1;
            }
        }
        spec.env
            .push(("GIT_CONFIG_COUNT".into(), count.to_string()));
        let output = SystemProcessRunner
            .run(spec, CancellationToken::new())
            .await?;
        if output.exit_code != 0 || output.signaled || output.truncated {
            return Err(WorktreeError::Git(
                String::from_utf8_lossy(&output.stderr).into_owned(),
            ));
        }
        Ok(output.stdout)
    }
    async fn repo(&self, repo: &Path) -> Result<PathBuf, WorktreeError> {
        if !repo.is_absolute() {
            return Err(WorktreeError::Invalid(
                "repository path must be absolute".into(),
            ));
        }
        // Strict walking rejects symbolic links in every component.
        Root::open(repo, true, None)?;
        let canonical = repo.canonicalize()?;
        let top = self
            .git(repo, vec!["rev-parse".into(), "--show-toplevel".into()])
            .await?;
        let top = std::str::from_utf8(&top)
            .map_err(|_| WorktreeError::Invalid("non-UTF-8 repository path".into()))?
            .trim_end_matches('\n');
        if Path::new(top).canonicalize()? != canonical || repo != canonical {
            return Err(WorktreeError::Invalid(
                "repository path must be the canonical Git root".into(),
            ));
        }
        Ok(canonical)
    }
    fn subdir(&self, name: &str) -> Result<Root, WorktreeError> {
        if let Ok(root) = self.root.open_dir(name) {
            return Ok(root);
        }
        match self.root.mkdir_at(name, 0o700) {
            Ok(()) => (),
            Err(e) => {
                if self.root.open_dir(name).is_err() {
                    return Err(e.into());
                }
            }
        }
        Ok(self.root.open_dir(name)?)
    }
    async fn lock(
        &self,
        repo: &Path,
        cancel: CancellationToken,
    ) -> Result<LockFile, WorktreeError> {
        let locks = self.subdir(".locks")?;
        let digest =
            ring::digest::digest(&ring::digest::SHA256, repo.as_os_str().as_encoded_bytes());
        let name: String = digest.as_ref().iter().map(|b| format!("{b:02x}")).collect();
        use std::os::fd::AsFd;
        let lock = LockFile::open_at(locks.as_fd(), &name)?;
        tokio::time::timeout(
            self.lock_timeout,
            lock.lock_async(LockMode::Exclusive, Duration::from_millis(25), cancel),
        )
        .await
        .map_err(|_| WorktreeError::LockTimeout)??;
        Ok(lock)
    }
    /// Create a branch and isolated checkout for a drone.
    pub async fn create(
        &self,
        topic_slug: &str,
        repo_root: &Path,
        drone_id: Uuid,
    ) -> Result<WorktreeInfo, WorktreeError> {
        self.create_with_cancel(topic_slug, repo_root, drone_id, CancellationToken::new())
            .await
    }
    /// Create a checkout with caller-controlled cancellation while waiting for the lock.
    pub async fn create_with_cancel(
        &self,
        topic_slug: &str,
        repo_root: &Path,
        drone_id: Uuid,
        cancel: CancellationToken,
    ) -> Result<WorktreeInfo, WorktreeError> {
        if !noko_fsafe::valid_component(topic_slug.as_bytes()) || topic_slug == ".locks" {
            return Err(WorktreeError::Invalid("invalid topic slug".into()));
        }
        let repo_root = self.repo(repo_root).await?;
        let _lock = self.lock(&repo_root, cancel).await?;
        let base = self
            .git(&repo_root, vec!["rev-parse".into(), "HEAD".into()])
            .await?;
        let base_commit = String::from_utf8(base)
            .map_err(|_| WorktreeError::Invalid("invalid commit".into()))?
            .trim()
            .to_owned();
        let topic = self.subdir(topic_slug)?;
        let path = topic.stable_path()?.join(drone_id.to_string());
        let branch = format!("noko/drone-{drone_id}");
        let path_arg = path
            .to_str()
            .ok_or_else(|| WorktreeError::Invalid("non-UTF-8 worktree path".into()))?
            .to_owned();
        if path.exists() {
            let existing_branch = self
                .git(&path, vec!["branch".into(), "--show-current".into()])
                .await?;
            let existing_head = self
                .git(&path, vec!["rev-parse".into(), "HEAD".into()])
                .await?;
            if String::from_utf8_lossy(&existing_branch).trim() != branch
                || String::from_utf8_lossy(&existing_head).trim() != base_commit
            {
                return Err(WorktreeError::Invalid(
                    "existing worktree does not match reserved drone".into(),
                ));
            }
            let expected = (path.clone(), branch.clone(), base_commit.clone());
            return Ok(WorktreeInfo {
                path,
                branch,
                base_commit,
                repo_root,
                expected,
            });
        }
        self.git(
            &repo_root,
            vec![
                "worktree".into(),
                "add".into(),
                "-b".into(),
                branch.clone(),
                path_arg,
                base_commit.clone(),
            ],
        )
        .await?;
        let expected = (path.clone(), branch.clone(), base_commit.clone());
        Ok(WorktreeInfo {
            path,
            branch,
            base_commit,
            repo_root,
            expected,
        })
    }
    /// Remove the checkout while retaining its branch and reporting new commits.
    pub async fn finalize(&self, info: &WorktreeInfo) -> Result<FinalizeReport, WorktreeError> {
        self.finalize_with_cancel(info, CancellationToken::new())
            .await
    }
    /// Finalize a checkout with caller-controlled cancellation while waiting for the lock.
    pub async fn finalize_with_cancel(
        &self,
        info: &WorktreeInfo,
        cancel: CancellationToken,
    ) -> Result<FinalizeReport, WorktreeError> {
        if (&info.path, &info.branch, &info.base_commit)
            != (&info.expected.0, &info.expected.1, &info.expected.2)
        {
            return Err(WorktreeError::Invalid(
                "worktree information was modified".into(),
            ));
        }
        let root_path = self.root.stable_path()?;
        if !info.path.starts_with(&root_path) {
            return Err(WorktreeError::Invalid(
                "worktree belongs to another root".into(),
            ));
        }
        let repo = self.repo(&info.repo_root).await?;
        let _lock = self.lock(&repo, cancel).await?;
        let output = self
            .git(
                &repo,
                vec![
                    "rev-list".into(),
                    format!("{}..{}", info.base_commit, info.branch),
                ],
            )
            .await?;
        let commits = std::str::from_utf8(&output)
            .map_err(|_| WorktreeError::Invalid("invalid rev-list output".into()))?
            .lines()
            .map(str::to_owned)
            .collect();
        let path = info
            .path
            .to_str()
            .ok_or_else(|| WorktreeError::Invalid("non-UTF-8 worktree path".into()))?;
        self.git(
            &repo,
            vec![
                "worktree".into(),
                "remove".into(),
                "--force".into(),
                path.into(),
            ],
        )
        .await?;
        Ok(FinalizeReport {
            commits,
            branch: info.branch.clone(),
        })
    }
    /// Remove a worktree and its branch after a failed launch.
    pub async fn discard(&self, info: &WorktreeInfo) -> Result<(), WorktreeError> {
        self.finalize(info).await?;
        let repo = self.repo(&info.repo_root).await?;
        let _lock = self.lock(&repo, CancellationToken::new()).await?;
        self.git(
            &repo,
            vec!["branch".into(), "-D".into(), info.branch.clone()],
        )
        .await?;
        Ok(())
    }
    /// Obtain a binary patch of tracked changes, excluding secrets and caller deny globs.
    pub async fn dirty_patch(
        &self,
        repo_root: &Path,
        deny_globs: &[String],
    ) -> Result<Vec<u8>, WorktreeError> {
        if deny_globs
            .iter()
            .any(|glob| glob.is_empty() || glob.starts_with(':'))
        {
            return Err(WorktreeError::Invalid(
                "deny glob contains pathspec magic".into(),
            ));
        }
        let repo = self.repo(repo_root).await?;
        let mut args: Vec<String> = [
            "diff",
            "--binary",
            "--no-color",
            "--src-prefix=a/",
            "--dst-prefix=b/",
            "--no-relative",
            "HEAD",
            "--",
            ".",
            ":(exclude,glob)**/.env*",
        ]
        .into_iter()
        .map(str::to_owned)
        .collect();
        args.extend(
            deny_globs
                .iter()
                .map(|glob| format!(":(exclude,glob){glob}")),
        );
        self.git(&repo, args).await
    }
}
