//! Validated GitHub package references and argv-only checkout.
use std::{
    env,
    ffi::OsString,
    fs,
    path::{Path, PathBuf},
};

use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use tokio_util::sync::CancellationToken;

/// A validated GitHub repository and optional package directory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GitHubSource {
    pub owner: String,
    pub repository: String,
    pub branch: Option<String>,
    pub package_path: Option<String>,
}

/// Checkout failure, including a distinct stderr diagnostic when available.
#[derive(Debug, thiserror::Error)]
pub enum GitHubError {
    #[error("invalid GitHub package URL")]
    InvalidUrl,
    #[error("invalid GitHub revision")]
    InvalidRevision,
    #[error("git executable not found")]
    ExecutableNotFound,
    #[error("git operation cancelled")]
    Cancelled,
    #[error("git command failed: {0}")]
    Git(String),
    #[error("unsafe or missing package directory")]
    UnsafePackage,
    #[error("checkout I/O: {0}")]
    Io(#[from] std::io::Error),
}

fn safe_component(s: &str) -> bool {
    !s.is_empty()
        && s != "."
        && s != ".."
        && s.len() <= 120
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'-'))
}

/// True only for a full lowercase Git commit ID.
pub fn valid_revision(s: &str) -> bool {
    matches!(s.len(), 40 | 64)
        && s.bytes()
            .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
}

impl GitHubSource {
    /// Parse the supported literal GitHub URL grammar without URL normalization.
    pub fn parse(url: &str) -> Result<Self, GitHubError> {
        let rest = url
            .strip_prefix("https://github.com/")
            .ok_or(GitHubError::InvalidUrl)?;
        let parts: Vec<_> = rest.split('/').collect();
        if !(parts.len() == 2 || (parts.len() >= 5 && parts[2] == "tree"))
            || !parts.iter().all(|part| safe_component(part))
            || (parts.len() > 2
                && parts[4..]
                    .iter()
                    .any(|part| part.eq_ignore_ascii_case(".git")))
        {
            return Err(GitHubError::InvalidUrl);
        }
        let repository = parts[1].strip_suffix(".git").unwrap_or(parts[1]);
        if !safe_component(repository) {
            return Err(GitHubError::InvalidUrl);
        }
        Ok(Self {
            owner: parts[0].into(),
            repository: repository.into(),
            branch: (parts.len() > 2).then(|| parts[3].into()),
            package_path: (parts.len() > 2).then(|| parts[4..].join("/")),
        })
    }

    /// Canonical clone URL.
    pub fn clone_url(&self) -> String {
        format!("https://github.com/{}/{}.git", self.owner, self.repository)
    }
}

/// Resolve the configured executable using the same precedence for checkout and publish.
pub fn git_executable(
    noko: Option<OsString>,
    riela: Option<OsString>,
    path: Option<OsString>,
    cwd: &Path,
) -> Result<PathBuf, GitHubError> {
    let executable = noko
        .filter(|v| !v.is_empty())
        .or_else(|| riela.filter(|v| !v.is_empty()))
        .unwrap_or_else(|| "git".into());
    let p = PathBuf::from(executable);
    if p.components().count() > 1 || p.is_absolute() {
        let candidate = if p.is_absolute() { p } else { cwd.join(p) };
        return fs::canonicalize(candidate).map_err(|_| GitHubError::ExecutableNotFound);
    }
    for dir in env::split_paths(&path.unwrap_or_default()) {
        let candidate = if dir.is_absolute() {
            dir.join(&p)
        } else {
            cwd.join(dir).join(&p)
        };
        if candidate.is_file() {
            return fs::canonicalize(candidate).map_err(|_| GitHubError::ExecutableNotFound);
        }
    }
    Err(GitHubError::ExecutableNotFound)
}

/// A checkout whose temporary root remains owned by the caller.
#[derive(Debug)]
pub struct Checkout {
    pub temporary_root: PathBuf,
    pub package_directory: PathBuf,
    pub revision: String,
    pub stderr: Vec<String>,
}

/// Shared injectable git command seam for checkout and publication.
///
/// The caller's token is handed to the runner, which terminates the git process
/// group when it fires. No further command starts once it has fired.
pub async fn run_git(
    runner: &dyn ProcessRunner,
    executable: &Path,
    cwd: &Path,
    args: Vec<String>,
    cancel: &CancellationToken,
) -> Result<RunResult, GitHubError> {
    if cancel.is_cancelled() {
        return Err(GitHubError::Cancelled);
    }
    let mut spec = CommandSpec::new(executable);
    spec.args = args;
    spec.dir = Some(cwd.to_path_buf());
    spec.stdout_limit = Some(1024 * 1024);
    spec.stderr_limit = Some(1024 * 1024);
    spec.output_limit = Some(2 * 1024 * 1024);
    let result = runner
        .run(spec, cancel.clone())
        .await
        .map_err(|e| match e {
            ProcrunError::Cancelled => GitHubError::Cancelled,
            other => GitHubError::Git(other.to_string()),
        })?;
    if result.exit_code != 0 || result.signaled || result.truncated || result.survivors != 0 {
        return Err(GitHubError::Git(
            String::from_utf8_lossy(&result.stderr).into_owned(),
        ));
    }
    Ok(result)
}

fn copy_package(src: &Path, dest: &Path, root: bool) -> Result<(), GitHubError> {
    fs::create_dir(dest)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        if root && entry.file_name() == ".git" {
            continue;
        }
        let ty = entry.file_type()?;
        if ty.is_symlink() {
            return Err(GitHubError::UnsafePackage);
        }
        if ty.is_dir() {
            copy_package(&entry.path(), &dest.join(entry.file_name()), false)?;
        } else if ty.is_file() {
            fs::copy(entry.path(), dest.join(entry.file_name()))?;
        } else {
            return Err(GitHubError::UnsafePackage);
        }
    }
    Ok(())
}

/// Environment values supplied by the caller for selecting Git.
#[derive(Debug, Clone, Default)]
pub struct GitEnvironment {
    pub noko_git_executable: Option<OsString>,
    pub riela_git_executable: Option<OsString>,
    pub path: Option<OsString>,
}

/// Checkout using explicitly supplied Git configuration.
pub async fn checkout_from_env(
    source: &GitHubSource,
    working_directory: &Path,
    revision: Option<&str>,
    runner: &dyn ProcessRunner,
    environment: &GitEnvironment,
    cancel: &CancellationToken,
) -> Result<Checkout, GitHubError> {
    let cwd = fs::canonicalize(working_directory)?;
    let executable = git_executable(
        environment.noko_git_executable.clone(),
        environment.riela_git_executable.clone(),
        environment.path.clone(),
        &cwd,
    )?;
    checkout(source, &cwd, revision, runner, &executable, cancel).await
}

/// Clone and select a package. The caller removes the returned temporary root.
pub async fn checkout(
    source: &GitHubSource,
    working_directory: &Path,
    revision: Option<&str>,
    runner: &dyn ProcessRunner,
    executable: &Path,
    cancel: &CancellationToken,
) -> Result<Checkout, GitHubError> {
    if revision.is_some_and(|s| !valid_revision(s)) {
        return Err(GitHubError::InvalidRevision);
    }
    // Revalidate public fields before they reach git or filesystem paths.
    let original = if let (Some(branch), Some(path)) = (&source.branch, &source.package_path) {
        format!("{}/tree/{branch}/{path}", source.clone_url())
    } else if source.branch.is_none() && source.package_path.is_none() {
        source.clone_url()
    } else {
        return Err(GitHubError::InvalidUrl);
    };
    if GitHubSource::parse(&original)? != *source {
        return Err(GitHubError::InvalidUrl);
    }
    let cwd = fs::canonicalize(working_directory)?;
    let temporary_root = cwd.join(format!("noko-github-{}", uuid::Uuid::new_v4()));
    fs::create_dir(&temporary_root)?;
    let git = Git {
        runner,
        executable,
        cwd: &cwd,
        cancel,
    };
    let result = checkout_inner(source, &git, &temporary_root, revision).await;
    if result.is_err() {
        let _ = fs::remove_dir_all(&temporary_root);
    }
    result
}

/// One checkout's fixed git invocation context.
struct Git<'a> {
    runner: &'a dyn ProcessRunner,
    executable: &'a Path,
    cwd: &'a Path,
    cancel: &'a CancellationToken,
}

impl Git<'_> {
    async fn run(&self, args: Vec<String>) -> Result<RunResult, GitHubError> {
        run_git(self.runner, self.executable, self.cwd, args, self.cancel).await
    }
}

async fn checkout_inner(
    source: &GitHubSource,
    git: &Git<'_>,
    temporary_root: &Path,
    revision: Option<&str>,
) -> Result<Checkout, GitHubError> {
    let repository = temporary_root.join("repository");
    let repo = repository
        .to_str()
        .ok_or(GitHubError::UnsafePackage)?
        .to_owned();
    let mut args = vec![
        "clone".into(),
        "--quiet".into(),
        "--depth".into(),
        "1".into(),
        "--filter=blob:none".into(),
    ];
    if source.package_path.is_some() {
        args.push("--sparse".into());
    }
    if revision.is_some() {
        args.push("--no-checkout".into());
    } else if let Some(branch) = &source.branch {
        args.extend(["--branch".into(), branch.clone()]);
    }
    args.extend([source.clone_url(), repo.clone()]);
    let mut stderr = Vec::new();
    stderr.push(String::from_utf8_lossy(&git.run(args).await?.stderr).into_owned());
    if let Some(rev) = revision {
        for action in [
            vec!["fetch", "--quiet", "--depth", "1", "origin", rev],
            vec!["checkout", "--quiet", "--detach", rev],
        ] {
            let mut args = vec!["-C".into(), repo.clone()];
            args.extend(action.into_iter().map(String::from));
            stderr.push(String::from_utf8_lossy(&git.run(args).await?.stderr).into_owned());
        }
    }
    if let Some(path) = &source.package_path {
        let args = vec![
            "-C".into(),
            repo.clone(),
            "sparse-checkout".into(),
            "set".into(),
            "--".into(),
            path.clone(),
        ];
        stderr.push(String::from_utf8_lossy(&git.run(args).await?.stderr).into_owned());
    }
    let output = git
        .run(vec!["-C".into(), repo, "rev-parse".into(), "HEAD".into()])
        .await?;
    stderr.push(String::from_utf8_lossy(&output.stderr).into_owned());
    let checked = std::str::from_utf8(&output.stdout)
        .map_err(|_| GitHubError::InvalidRevision)?
        .trim();
    if !valid_revision(checked) || revision.is_some_and(|rev| rev != checked) {
        return Err(GitHubError::InvalidRevision);
    }
    let root = fs::canonicalize(&repository)?;
    let mut selected = repository.clone();
    if let Some(path) = &source.package_path {
        for component in path.split('/') {
            selected.push(component);
            if fs::symlink_metadata(&selected)?.file_type().is_symlink() {
                return Err(GitHubError::UnsafePackage);
            }
        }
    }
    let selected = fs::canonicalize(selected)?;
    if !selected.starts_with(&root) || !selected.is_dir() {
        return Err(GitHubError::UnsafePackage);
    }
    let package_directory = temporary_root.join("package");
    copy_package(&selected, &package_directory, selected == root)?;
    if !package_directory.join("noko-package.json").is_file()
        && !package_directory.join("riela-package.json").is_file()
        && !package_directory.join("noko-plugin.toml").is_file()
    {
        return Err(GitHubError::UnsafePackage);
    }
    Ok(Checkout {
        temporary_root: temporary_root.to_path_buf(),
        package_directory,
        revision: checked.into(),
        stderr,
    })
}

#[cfg(test)]
mod revision_length_tests {
    use super::valid_revision;

    #[test]
    fn accepts_only_full_lowercase_sha1_and_sha256_ids() {
        assert!(valid_revision(&"a".repeat(40)));
        assert!(valid_revision(&"b".repeat(64)));
        assert!(!valid_revision(&"a".repeat(41)));
        assert!(!valid_revision(&"A".repeat(64)));
    }
}
