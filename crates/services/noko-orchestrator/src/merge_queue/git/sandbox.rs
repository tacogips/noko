//! Host-configured fail-closed sandbox runner for Git and the test gate.
use super::{GitOutput, MergeError, SandboxRunner};
use noko_clock::{Clock, SystemClock};
use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
use noko_sandbox::{HostPaths, NetworkPolicy, SandboxBackend, SandboxPolicy};
use std::{
    path::{Path, PathBuf},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

/// Executes the selected commands in `noko-sandbox` with explicit policy inputs.
pub struct NokoSandboxRunner {
    git: PathBuf,
    test: PathBuf,
    test_args: Vec<String>,
    policy: SandboxPolicy,
    git_common_dir: PathBuf,
    host: HostPaths,
    timeout: Duration,
}
impl NokoSandboxRunner {
    /// Resolve Git's common metadata directory from the repository itself.
    ///
    /// This is required for linked worktrees, whose `.git` file points into a
    /// directory underneath the shared metadata directory.
    #[allow(clippy::too_many_arguments)]
    pub fn for_repository(
        git: PathBuf,
        test: PathBuf,
        test_args: Vec<String>,
        policy: SandboxPolicy,
        host: HostPaths,
        timeout: Duration,
        repository: &Path,
    ) -> Result<Self, MergeError> {
        if !git.is_absolute() || !repository.is_absolute() {
            return Err(MergeError::Workspace(
                "absolute Git and repository paths are required".into(),
            ));
        }
        let mut spec = CommandSpec::new(&git);
        spec.dir = Some(repository.to_path_buf());
        spec.inherit_env = false;
        spec.args = ["rev-parse", "--path-format=absolute", "--git-common-dir"]
            .into_iter()
            .map(str::to_owned)
            .collect();
        spec.deadline = Some(SystemClock.now() + timeout);
        spec.stdout_limit = Some(16 * 1024);
        spec.stderr_limit = Some(16 * 1024);
        let output = run_git_metadata(spec)?;
        if output.exit_code != 0 || output.signaled || output.truncated || output.survivors != 0 {
            return Err(MergeError::Workspace(
                "cannot resolve Git common directory".into(),
            ));
        }
        let common = std::str::from_utf8(&output.stdout)
            .map_err(|_| MergeError::Workspace("non-UTF-8 Git common directory".into()))?
            .strip_suffix('\n')
            .ok_or_else(|| MergeError::Workspace("invalid Git output".into()))?;
        if common.contains(['\r', '\n']) {
            return Err(MergeError::Workspace("invalid Git common directory".into()));
        }
        Self::new(
            git,
            test,
            test_args,
            policy,
            host,
            timeout,
            PathBuf::from(common),
        )
    }

    pub fn new(
        git: PathBuf,
        test: PathBuf,
        test_args: Vec<String>,
        policy: SandboxPolicy,
        host: HostPaths,
        timeout: Duration,
        git_common_dir: PathBuf,
    ) -> Result<Self, MergeError> {
        if !git.is_absolute()
            || !test.is_absolute()
            || !git_common_dir.is_absolute()
            || policy.network != NetworkPolicy::Denied
            || !matches!(
                policy.backend,
                SandboxBackend::Seatbelt | SandboxBackend::Bubblewrap
            )
            || timeout.is_zero()
        {
            return Err(MergeError::Workspace("absolute executables, a local sandbox backend, network denial and timeout are required".into()));
        }
        let git_common_dir = git_common_dir
            .canonicalize()
            .map_err(|e| MergeError::Workspace(format!("invalid Git common directory: {e}")))?;
        if !git_common_dir.is_dir() {
            return Err(MergeError::Workspace(
                "Git common directory is not a directory".into(),
            ));
        }
        Ok(Self {
            git,
            test,
            test_args,
            policy,
            git_common_dir,
            host,
            timeout,
        })
    }
    fn run(
        &self,
        dir: &Path,
        path: &Path,
        args: Vec<String>,
        input: &[u8],
        test_gate: bool,
    ) -> Result<GitOutput, MergeError> {
        let mut policy = self.policy.clone();
        policy.working_dir = dir.to_path_buf();
        if test_gate {
            // Git needs write access for worktree and ref operations, but the
            // untrusted gate must never inherit it through a worktree gitdir.
            policy.deny_write_paths.push(self.git_common_dir.clone());
        }
        let mut spec = CommandSpec::new(path);
        spec.args = args;
        spec.dir = Some(dir.to_path_buf());
        spec.inherit_env = false;
        spec.stdin = Some(input.to_vec());
        spec.deadline = Some(SystemClock.now() + self.timeout);
        spec.stdout_limit = Some(16 * 1024 * 1024);
        spec.stderr_limit = Some(1024 * 1024);
        let host = self.host.clone();
        // A dedicated runtime avoids nesting block_on inside a host Tokio runtime.
        let result = std::thread::scope(|scope| {
            scope
                .spawn(move || {
                    let runtime = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .map_err(|e| MergeError::Workspace(e.to_string()))?;
                    runtime.block_on(async {
                        match policy.backend {
                            SandboxBackend::Seatbelt => noko_sandbox::run_seatbelt(
                                &policy,
                                &host,
                                spec,
                                &SystemProcessRunner,
                                CancellationToken::new(),
                            )
                            .await
                            .map_err(|e| MergeError::Workspace(e.to_string())),
                            SandboxBackend::Bubblewrap => noko_sandbox::run_bubblewrap(
                                &policy,
                                &host,
                                spec,
                                &SystemProcessRunner,
                                CancellationToken::new(),
                            )
                            .await
                            .map_err(|e| MergeError::Workspace(e.to_string())),
                            _ => Err(MergeError::Workspace("unsupported sandbox backend".into())),
                        }
                    })
                })
                .join()
                .map_err(|_| MergeError::Workspace("sandbox runner panicked".into()))?
        })?;
        if result.signaled || result.truncated || result.survivors != 0 {
            return Err(MergeError::Workspace(
                "sandbox process terminated or output truncated".into(),
            ));
        }
        Ok(GitOutput {
            success: result.exit_code == 0,
            exit_code: result.exit_code,
            stdout: result.stdout,
            stderr: result.stderr,
        })
    }
}

fn run_git_metadata(spec: CommandSpec) -> Result<noko_procrun::RunResult, MergeError> {
    std::thread::scope(|scope| {
        scope
            .spawn(move || {
                let runtime = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .map_err(|e| MergeError::Workspace(e.to_string()))?;
                runtime
                    .block_on(SystemProcessRunner.run(spec, CancellationToken::new()))
                    .map_err(|e| MergeError::Workspace(e.to_string()))
            })
            .join()
            .map_err(|_| MergeError::Workspace("Git metadata runner panicked".into()))?
    })
}

impl SandboxRunner for NokoSandboxRunner {
    fn git(&self, dir: &Path, args: &[String], stdin: &[u8]) -> Result<GitOutput, MergeError> {
        self.run(dir, &self.git, args.to_vec(), stdin, false)
    }
    fn test_gate(&self, dir: &Path) -> Result<GitOutput, MergeError> {
        self.run(dir, &self.test, self.test_args.clone(), &[], true)
    }
}

#[cfg(test)]
mod repository_tests {
    use super::*;
    use noko_sandbox::SandboxIpcProfile;

    #[test]
    fn common_directory_is_resolved_from_repository() {
        let temp = tempfile::tempdir().unwrap();
        let repo = temp.path().join("repo");
        std::fs::create_dir(&repo).unwrap();
        let mut init = CommandSpec::new("/usr/bin/git");
        init.dir = Some(repo.clone());
        init.inherit_env = false;
        init.args = vec!["init".into(), "--quiet".into()];
        init.deadline = Some(SystemClock.now() + Duration::from_secs(10));
        assert_eq!(run_git_metadata(init).unwrap().exit_code, 0);
        let policy = SandboxPolicy {
            backend: SandboxBackend::Seatbelt,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: repo.clone(),
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: vec![],
            credential_paths: vec![],
            environment: Default::default(),
        };
        let host = HostPaths {
            app_root: temp.path().join("app"),
            owner_home: temp.path().join("home"),
            state_dir: temp.path().join("state"),
        };
        let runner = NokoSandboxRunner::for_repository(
            "/usr/bin/git".into(),
            "/bin/sh".into(),
            vec![],
            policy,
            host,
            Duration::from_secs(10),
            &repo,
        )
        .unwrap();
        assert_eq!(
            runner.git_common_dir,
            repo.join(".git").canonicalize().unwrap()
        );
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use noko_sandbox::SandboxIpcProfile;

    #[test]
    fn hostile_gate_cannot_write_linked_git_metadata() {
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        let root = temp.path().canonicalize().unwrap();
        let common = root.join("repo.git");
        let linked = common.join("worktrees/scratch");
        let work = root.join("work");
        let host = HostPaths {
            app_root: root.join("app"),
            owner_home: root.join("owner"),
            state_dir: root.join("state"),
        };
        for dir in [
            &linked,
            &common.join("refs/heads"),
            &common.join("hooks"),
            &work,
            &host.app_root,
            &host.owner_home,
            &host.state_dir,
        ] {
            std::fs::create_dir_all(dir).unwrap();
        }
        std::fs::write(work.join(".git"), format!("gitdir: {}\n", linked.display())).unwrap();
        for path in ["config", "refs/heads/main", "hooks/pre-commit"] {
            std::fs::write(common.join(path), b"original").unwrap();
        }
        let policy = SandboxPolicy {
            backend: SandboxBackend::Seatbelt,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: work.clone(),
            read_paths: vec![common.clone()],
            // Deliberately grant this root: the gate's nested deny must win.
            write_paths: vec![common.clone()],
            deny_write_paths: Vec::new(),
            credential_paths: Vec::new(),
            environment: Default::default(),
        };
        let script = "read -r label dir < .git; for f in config refs/heads/main hooks/pre-commit; do printf hostile > \"$dir/../../$f\" 2>/dev/null || :; done; printf ok > gate-ok";
        let runner = NokoSandboxRunner::new(
            "/usr/bin/git".into(),
            "/bin/sh".into(),
            vec!["-c".into(), script.into()],
            policy,
            host,
            Duration::from_secs(10),
            common.clone(),
        )
        .unwrap();
        let result = runner.test_gate(&work).unwrap();
        assert!(result.success);
        assert_eq!(std::fs::read(work.join("gate-ok")).unwrap(), b"ok");
        for path in ["config", "refs/heads/main", "hooks/pre-commit"] {
            assert_eq!(std::fs::read(common.join(path)).unwrap(), b"original");
        }
    }
}
