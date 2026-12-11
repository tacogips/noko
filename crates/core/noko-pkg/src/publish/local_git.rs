use std::path::{Path, PathBuf};

use noko_procrun::ProcessRunner;
use tokio_util::sync::CancellationToken;

use super::{PublishError, PublishRequest};
use crate::github::{GitEnvironment, GitHubError, git_executable, run_git};
use crate::index::{PublicationRecord, package_filesystem_key};

pub(super) async fn prepare(
    request: &PublishRequest,
    runner: &dyn ProcessRunner,
    environment: &GitEnvironment,
    cancel: &CancellationToken,
) -> Result<PathBuf, PublishError> {
    let branch = &request.branch;
    if branch.is_empty()
        || branch.starts_with('-')
        || branch.contains("..")
        || !branch
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'/' | b'-' | b'_' | b'.'))
    {
        return Err(PublishError::InvalidBranch);
    }
    let executable = git_executable(
        environment.noko_git_executable.clone(),
        environment.riela_git_executable.clone(),
        environment.path.clone(),
        &request.working_directory,
    )?;
    let checkout = request
        .registry_root
        .to_str()
        .ok_or(noko_fsafe::FsafeError::InvalidPath)?;
    let status = run_git(
        runner,
        &executable,
        &request.working_directory,
        vec![
            "-C".into(),
            checkout.into(),
            "status".into(),
            "--porcelain".into(),
        ],
        cancel,
    )
    .await?;
    if !status.stdout.is_empty() {
        return Err(PublishError::DirtyCheckout);
    }
    let exists = run_git(
        runner,
        &executable,
        &request.working_directory,
        vec![
            "-C".into(),
            checkout.into(),
            "show-ref".into(),
            "--verify".into(),
            "--quiet".into(),
            format!("refs/heads/{branch}"),
        ],
        cancel,
    )
    .await
    .is_ok();
    let mut args = vec!["-C".into(), checkout.into(), "checkout".into()];
    if !exists {
        args.push("-b".into());
    }
    args.push(branch.clone());
    run_git(
        runner,
        &executable,
        &request.working_directory,
        args,
        cancel,
    )
    .await?;
    Ok(executable)
}

pub(super) async fn finish(
    request: &PublishRequest,
    runner: &dyn ProcessRunner,
    executable: &Path,
    publication: &PublicationRecord,
    cancel: &CancellationToken,
) -> Result<String, PublishError> {
    let checkout = request
        .registry_root
        .to_str()
        .ok_or(noko_fsafe::FsafeError::InvalidPath)?;
    let cwd = &request.working_directory;
    let key = package_filesystem_key(&publication.package_name);
    run_git(
        runner,
        executable,
        cwd,
        vec![
            "-C".into(),
            checkout.into(),
            "add".into(),
            "-A".into(),
            "--".into(),
            format!("packages/{key}"),
            format!("registry/{key}.json"),
            "registry-index.json".into(),
        ],
        cancel,
    )
    .await?;
    run_git(
        runner,
        executable,
        cwd,
        vec![
            "-C".into(),
            checkout.into(),
            "-c".into(),
            "core.hooksPath=/dev/null".into(),
            "commit".into(),
            "-m".into(),
            format!("Publish {key}"),
        ],
        cancel,
    )
    .await?;
    let revision = run_git(
        runner,
        executable,
        cwd,
        vec![
            "-C".into(),
            checkout.into(),
            "rev-parse".into(),
            "HEAD".into(),
        ],
        cancel,
    )
    .await?;
    let sha = String::from_utf8(revision.stdout)
        .map_err(|_| PublishError::InvalidRevision)?
        .trim()
        .to_owned();
    // Only the effective push URL is used for this decision; remote URLs are never contacted.
    let origin = run_git(
        runner,
        executable,
        cwd,
        vec![
            "-C".into(),
            checkout.into(),
            "remote".into(),
            "get-url".into(),
            "--push".into(),
            "--all".into(),
            "origin".into(),
        ],
        cancel,
    )
    .await;
    let destination = match &origin {
        Ok(output) => std::str::from_utf8(&output.stdout).ok(),
        // Cancellation is not a missing origin and must not select a fallback.
        Err(GitHubError::Cancelled) => return Err(GitHubError::Cancelled.into()),
        Err(_) => request.registry_url.as_deref(),
    };
    if let Some(value) = destination {
        let value = value.strip_suffix('\n').unwrap_or(value);
        let local = value
            .strip_prefix("file://")
            .map(|p| p.starts_with('/'))
            .unwrap_or_else(|| {
                !value.is_empty() && !value.starts_with('-') && !value.contains(':')
            });
        if local && !value.contains('\n') && !value.contains('\r') {
            run_git(
                runner,
                executable,
                cwd,
                vec![
                    "-C".into(),
                    checkout.into(),
                    "push".into(),
                    "--no-verify".into(),
                    value.into(),
                    format!("HEAD:refs/heads/{}", request.branch),
                ],
                cancel,
            )
            .await?;
        }
    }
    Ok(sha)
}
