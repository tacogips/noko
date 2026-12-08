mod index;

use super::{PublishError, PublishMode, PublishRequest, PullRequestRequest, PullRequestTransport};
use crate::github::{GitEnvironment, GitHubError, git_executable, run_git, valid_revision};
use index::{Invocation, PrivateIndex, Repository, words};
use noko_dirtxn::pinfs::PinnedRoot;
use noko_procrun::ProcessRunner;
use std::{path::Path, time::Duration};
use tokio_util::sync::CancellationToken;

/// Bound on the read-only probe that must outlive a cancelled publication.
const PROBE_LIMIT: Duration = Duration::from_secs(30);

fn output_revision(bytes: &[u8]) -> Result<String, PublishError> {
    let revision = std::str::from_utf8(bytes)
        .map_err(|_| PublishError::InvalidRevision)?
        .trim();
    if !valid_revision(revision) {
        return Err(PublishError::InvalidRevision);
    }
    Ok(revision.to_owned())
}

pub(super) async fn prepare(
    request: &PublishRequest,
    runner: &dyn ProcessRunner,
    environment: &GitEnvironment,
    cancel: &CancellationToken,
) -> Result<(std::path::PathBuf, String), PublishError> {
    if request.branch.is_empty()
        || request.branch.starts_with('-')
        || !request
            .branch
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'/' | b'-' | b'_' | b'.'))
        || request.branch.contains("..")
    {
        return Err(PublishError::InvalidBranch);
    }
    let invocation = Invocation::shared(runner);
    let runner = &invocation;
    let cwd = &request.working_directory;
    let executable = git_executable(
        environment.noko_git_executable.clone(),
        environment.riela_git_executable.clone(),
        environment.path.clone(),
        cwd,
    )?;
    let source = request
        .source
        .to_str()
        .ok_or(noko_fsafe::FsafeError::InvalidPath)?;
    let result = run_git(
        runner,
        &executable,
        cwd,
        vec![
            "-C".into(),
            source.into(),
            "rev-parse".into(),
            "HEAD".into(),
        ],
        cancel,
    )
    .await?;
    let revision = output_revision(&result.stdout)?;
    if request
        .source_revision
        .as_ref()
        .is_some_and(|expected| expected != &revision)
    {
        return Err(PublishError::InvalidRevision);
    }
    let configured = request
        .registry_url
        .as_deref()
        .ok_or(PublishError::DestinationMismatch)?;
    super::destination::verify(
        runner,
        &executable,
        cwd,
        &request.registry_root,
        configured,
        cancel,
    )
    .await
    .map_err(|_| {
        if cancel.is_cancelled() {
            GitHubError::Cancelled.into()
        } else {
            PublishError::DestinationMismatch
        }
    })?;
    let checkout = request
        .registry_root
        .to_str()
        .ok_or(noko_fsafe::FsafeError::InvalidPath)?;
    let status = run_git(
        runner,
        &executable,
        cwd,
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
    if request.mode == PublishMode::Direct {
        run_git(
            runner,
            &executable,
            cwd,
            vec![
                "-C".into(),
                checkout.into(),
                "push".into(),
                "--dry-run".into(),
                "--no-verify".into(),
                "origin".into(),
                format!("HEAD:{}", request.branch),
            ],
            cancel,
        )
        .await?;
    }
    Ok((executable, revision))
}

pub(super) async fn finish(
    request: &PublishRequest,
    runner: &dyn ProcessRunner,
    executable: &Path,
    pr: &dyn PullRequestTransport,
    key: &str,
    local: &super::local::LocalPublication,
    cancel: &CancellationToken,
) -> Result<(String, Option<String>), PublishError> {
    let cwd = &request.working_directory;
    let checkout = request
        .registry_root
        .to_str()
        .ok_or(noko_fsafe::FsafeError::InvalidPath)?;
    let branch = if request.mode == PublishMode::PullRequest {
        format!("noko/publish-{key}")
    } else {
        request.branch.clone()
    };
    let checkout_root = PinnedRoot::open_from_slash(&request.registry_root, false, None)?;
    let administrative = checkout_root.root().open_dir(".git")?;
    let repo = Repository {
        runner,
        executable,
        cwd,
        checkout,
        root: checkout_root.root(),
        administrative: &administrative,
        cancel,
    };
    let commit_sha = create_publication_commit(&repo, local, key, &branch).await?;
    let invocation = Invocation::shared(runner);
    let runner = &invocation;
    let configured =
        request
            .registry_url
            .as_deref()
            .ok_or_else(|| PublishError::DestinationChanged {
                branch: branch.clone(),
                commit_sha: commit_sha.clone(),
            })?;
    super::destination::verify(
        runner,
        executable,
        cwd,
        &request.registry_root,
        configured,
        cancel,
    )
    .await
    .map_err(|_| PublishError::DestinationChanged {
        branch: branch.clone(),
        commit_sha: commit_sha.clone(),
    })?;
    run_git(
        runner,
        executable,
        cwd,
        vec![
            "-C".into(),
            checkout.into(),
            "push".into(),
            "origin".into(),
            format!("{commit_sha}:refs/heads/{branch}"),
        ],
        cancel,
    )
    .await
    .map_err(|source| PublishError::PushUncertain {
        branch: branch.clone(),
        commit_sha: commit_sha.clone(),
        source,
    })?;
    let pr_url = if request.mode == PublishMode::PullRequest {
        Some(
            pr.create(&PullRequestRequest {
                checkout: request.registry_root.clone(),
                branch: branch.clone(),
                base: request.branch.clone(),
                title: format!("Publish {key}"),
                body: String::new(),
            })
            .await
            .map_err(|source| PublishError::PullRequestFailed {
                branch: branch.clone(),
                commit_sha: commit_sha.clone(),
                source: Box::new(source),
            })?,
        )
    } else {
        None
    };
    Ok((commit_sha, pr_url))
}

// Plumbing builds an object from an exact captured base and a separate index.
// There is no checkout, shared index write or porcelain commit hook. An
// immutable publication ref keeps the object available even if push fails.
async fn create_publication_commit(
    repo: &Repository<'_>,
    local: &super::local::LocalPublication,
    key: &str,
    branch: &str,
) -> Result<String, PublishError> {
    let base = repo
        .shared(words(["rev-parse", "HEAD"]))
        .await
        .map_err(PublishError::BeforeAdd)?;
    let base = output_revision(&base.stdout)
        .map_err(|_| PublishError::BeforeAdd(GitHubError::InvalidRevision))?;
    let paths = local.git_package_paths()?;
    let index = PrivateIndex::create(repo.administrative)?;
    if let Err(source) = index
        .run(repo, words(["read-tree", &base]), None, false)
        .await
    {
        return Err(precommit_error(repo, local, &base, &paths, source).await);
    }
    let (present, removed) = index::split_paths(repo.root, &paths)?;
    if !removed.is_empty() {
        // Old exact files may now be absent or replaced by directories. Never
        // pass such a path to git add, where it would recurse into new contents.
        let input = index::pathspecs(&removed).map_err(PublishError::BeforeAdd)?;
        let removed = index
            .run(
                repo,
                words(["update-index", "--force-remove", "-z", "--stdin"]),
                Some(input),
                false,
            )
            .await;
        if let Err(source) = removed {
            return Err(precommit_error(repo, local, &base, &paths, source).await);
        }
    }
    let input = index::pathspecs(&present).map_err(PublishError::BeforeAdd)?;
    let added = index
        .run(
            repo,
            words([
                "add",
                "--all",
                "--force",
                "--pathspec-from-file=-",
                "--pathspec-file-nul",
            ]),
            Some(input),
            false,
        )
        .await;
    if let Err(source) = added {
        return Err(precommit_error(repo, local, &base, &paths, source).await);
    }
    if local.git_package_paths()? != paths {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    if let Err(source) = index::verify(&index, repo, &base, key, &paths).await {
        return Err(precommit_error(repo, local, &base, &paths, source).await);
    }
    if local.git_package_paths()? != paths {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    let tree = index
        .run(repo, words(["write-tree"]), None, false)
        .await
        .and_then(|result| {
            output_revision(&result.stdout).map_err(|_| GitHubError::InvalidRevision)
        });
    let tree = match tree {
        Ok(tree) => tree,
        Err(source) => return Err(precommit_error(repo, local, &base, &paths, source).await),
    };
    let uncertain = |source| PublishError::CommitUncertain {
        branch: branch.into(),
        source,
    };
    let message = format!("Publish {key}");
    let object = index
        .run(
            repo,
            words(["commit-tree", &tree, "-p", &base, "-m", &message]),
            None,
            false,
        )
        .await
        .map_err(&uncertain)?;
    let commit =
        output_revision(&object.stdout).map_err(|_| uncertain(GitHubError::InvalidRevision))?;
    let reference = format!("refs/noko/publish/{commit}");
    let prior = "0000000000000000000000000000000000000000";
    index
        .run(
            repo,
            words(["update-ref", "--no-deref", &reference, &commit, prior]),
            None,
            false,
        )
        .await
        .map_err(|source| PublishError::CommitRetentionFailed {
            branch: branch.into(),
            commit_sha: commit.clone(),
            source,
        })?;
    Ok(commit)
}

async fn precommit_error(
    repo: &Repository<'_>,
    local: &super::local::LocalPublication,
    base: &str,
    paths: &[String],
    source: GitHubError,
) -> PublishError {
    // This read-only probe decides whether the registry can be rolled back, so
    // it runs even when the caller's cancellation caused the failure. Dropping
    // it at the limit kills its process group.
    let uncancelled = CancellationToken::new();
    let probe = Repository {
        cancel: &uncancelled,
        ..*repo
    };
    let unchanged = tokio::time::timeout(PROBE_LIMIT, probe.shared(words(["rev-parse", "HEAD"])))
        .await
        .ok()
        .and_then(Result::ok)
        .and_then(|result| output_revision(&result.stdout).ok())
        .is_some_and(|head| head == base);
    if unchanged
        && local
            .git_package_paths()
            .is_ok_and(|current| current == paths)
    {
        PublishError::BeforeAdd(source)
    } else {
        PublishError::AddUncertain(source)
    }
}
