//! Package publication preparation and execution.

mod backends;
mod destination;
mod local;
mod local_git;
mod projections;
mod synthesize;
mod transport;

use std::{future::Future, path::PathBuf, pin::Pin};

use noko_clock::{Clock, InstantUtc};
use noko_dirtxn::pinfs::PinnedRoot;
use noko_procrun::ProcessRunner;
use noko_registry::IntegrityStatus;
use tokio_util::sync::CancellationToken;

use crate::{
    github::{GitEnvironment, GitHubError, valid_revision},
    index::{IndexError, PublicationRecord},
    integrity::{IntegrityError, inspect_pinned_package},
    loop_readiness::{decode_workflow_loop, loop_notification_warnings, loop_readiness_issues},
    runner::ExternalResolver,
};

/// Publication mode for an existing local registry checkout.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PublishMode {
    Direct,
    PullRequest,
}

/// Inputs to a publication attempt.
#[derive(Debug, Clone)]
pub struct PublishRequest {
    pub source: PathBuf,
    pub working_directory: PathBuf,
    pub registry_root: PathBuf,
    pub registry_id: String,
    pub registry_url: Option<String>,
    pub dry_run: bool,
    pub yes: bool,
    pub force: bool,
    pub mode: PublishMode,
    pub branch: String,
    pub trusted_digest: Option<String>,
    pub source_revision: Option<String>,
}

/// PR arguments supplied to an injected transport.
#[derive(Debug, Clone)]
pub struct PullRequestRequest {
    pub checkout: PathBuf,
    pub branch: String,
    pub base: String,
    pub title: String,
    pub body: String,
}

/// Injectable PR transport; tests and callers control all remote operations.
pub trait PullRequestTransport: Send + Sync {
    fn create<'a>(
        &'a self,
        request: &'a PullRequestRequest,
    ) -> Pin<Box<dyn Future<Output = Result<String, PublishError>> + Send + 'a>>;
}

/// Concrete result of validating a publication.
#[derive(Debug, Clone)]
pub struct PublishRecord {
    pub publication: PublicationRecord,
    pub dry_run: bool,
    pub valid: bool,
    pub timestamp: InstantUtc,
    pub git_revision: Option<String>,
    /// Revision committed in the registry checkout, when Git transport ran.
    pub commit_sha: Option<String>,
    /// URL returned by the injected pull-request transport.
    pub pr_url: Option<String>,
    /// Deterministic bytes for the five working-directory metadata projections.
    pub projections: std::collections::BTreeMap<String, Vec<u8>>,
}

/// Publication preparation or execution failure.
#[derive(Debug, thiserror::Error)]
pub enum PublishError {
    #[error("publication requires --dry-run, --yes or --force")]
    ConfirmationRequired,
    #[error("invalid source revision")]
    InvalidRevision,
    #[error("package integrity does not match its declaration or trusted digest")]
    DigestMismatch,
    #[error("registry checkout has uncommitted changes")]
    DirtyCheckout,
    #[error("invalid target branch")]
    InvalidBranch,
    #[error("registry checkout origin does not match the configured GitHub repository")]
    DestinationMismatch,
    #[error("destination authorization failed after commit {commit_sha} on branch {branch}")]
    DestinationChanged { branch: String, commit_sha: String },
    #[error("publication failed before staging: {0}")]
    BeforeAdd(crate::github::GitHubError),
    #[error("trust record publication outcome is uncertain: {0}")]
    RecordPublicationUncertain(#[source] Box<PublishError>),
    #[error("package restoration after trust record publication failed: {rollback}")]
    RecordPackageRollbackFailed {
        source: Box<PublishError>,
        rollback: Box<PublishError>,
    },
    #[error("projection rollback is uncertain: {source}")]
    ProjectionRollbackUncertain {
        source: Box<PublishError>,
        rollback: Option<Box<PublishError>>,
    },
    #[error("git add outcome is uncertain: {0}")]
    AddUncertain(crate::github::GitHubError),
    /// The commit command failed but may have created a commit.
    #[error("commit outcome is uncertain on branch {branch}: {source}")]
    CommitUncertain {
        branch: String,
        source: crate::github::GitHubError,
    },
    /// Git created the commit, but its local publication reference could not be confirmed.
    #[error("could not retain commit {commit_sha} for branch {branch}: {source}")]
    CommitRetentionFailed {
        branch: String,
        commit_sha: String,
        source: crate::github::GitHubError,
    },
    /// A confirmed commit exists, but the push may have reached the remote.
    #[error("push outcome is uncertain for {commit_sha} on branch {branch}: {source}")]
    PushUncertain {
        branch: String,
        commit_sha: String,
        source: crate::github::GitHubError,
    },
    /// The push succeeded but creating the pull request failed.
    #[error(
        "push of {commit_sha} to {branch} succeeded but pull request creation failed: {source}"
    )]
    PullRequestFailed {
        branch: String,
        commit_sha: String,
        source: Box<PublishError>,
    },
    /// Push succeeded, but recording its outcome locally failed.
    #[error("push of {commit_sha} to {branch} succeeded but local finalization failed: {source}")]
    PostPushFailure {
        branch: String,
        commit_sha: String,
        pr_url: Option<String>,
        source: Box<PublishError>,
    },
    #[error(transparent)]
    Git(#[from] crate::github::GitHubError),
    #[error(transparent)]
    StoreLock(#[from] crate::store_lock::StoreLockError),
    #[error(transparent)]
    Archive(#[from] crate::archive::ArchiveError),
    #[error(transparent)]
    Integrity(#[from] IntegrityError),
    #[error(transparent)]
    Index(#[from] IndexError),
    #[error(transparent)]
    Manifest(#[from] crate::manifest::ManifestError),
    #[error(transparent)]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Bundle(#[from] noko_registry::bundle::resolved::BundleError),
}

/// Validate the publication and return a concrete record. Dry runs neither
/// mutate the checkout nor invoke a process or remote transport.
///
/// `cancel` terminates running git commands and prevents later ones. It is not
/// forwarded to the pull-request transport.
pub async fn publish(
    request: &PublishRequest,
    clock: &dyn Clock,
    runner: &dyn ProcessRunner,
    environment: &GitEnvironment,
    pr: &dyn PullRequestTransport,
    cancel: &CancellationToken,
) -> Result<PublishRecord, PublishError> {
    publish_with_registry(request, clock, runner, environment, pr, None, cancel).await
}

/// Publish into a local registry checkout without contacting a remote host.
///
/// This function is not cancellable. Callers holding a cancellation token must
/// use [`publish_local_registry_cancellable`].
pub async fn publish_local_registry(
    request: &PublishRequest,
    clock: &dyn Clock,
    runner: &dyn ProcessRunner,
    environment: &GitEnvironment,
    pr: &dyn PullRequestTransport,
) -> Result<PublishRecord, PublishError> {
    publish_local_registry_cancellable(
        request,
        clock,
        runner,
        environment,
        pr,
        &CancellationToken::new(),
    )
    .await
}

/// Like [`publish_local_registry`], but `cancel` terminates running git
/// commands and prevents later ones.
pub async fn publish_local_registry_cancellable(
    request: &PublishRequest,
    clock: &dyn Clock,
    runner: &dyn ProcessRunner,
    environment: &GitEnvironment,
    pr: &dyn PullRequestTransport,
    cancel: &CancellationToken,
) -> Result<PublishRecord, PublishError> {
    let ports = Ports {
        clock,
        runner,
        environment,
        pr,
        cancel,
    };
    let mode = PublishTarget {
        registry: None,
        local_only: true,
        external: None,
    };
    publish_with_registry_mode(request, &ports, mode).await
}

/// [`publish_local_registry`] with a host-authorized resolver for parents that
/// live outside the package, used for backend inference.
pub async fn publish_local_registry_with_resolver(
    request: &PublishRequest,
    clock: &dyn Clock,
    runner: &dyn ProcessRunner,
    environment: &GitEnvironment,
    pr: &dyn PullRequestTransport,
    external: Option<&(dyn ExternalResolver + Sync)>,
) -> Result<PublishRecord, PublishError> {
    let cancel = CancellationToken::new();
    let ports = Ports {
        clock,
        runner,
        environment,
        pr,
        cancel: &cancel,
    };
    let mode = PublishTarget {
        registry: None,
        local_only: true,
        external,
    };
    publish_with_registry_mode(request, &ports, mode).await
}

/// The injected effects and cancellation scope of one publication attempt.
struct Ports<'a> {
    clock: &'a dyn Clock,
    runner: &'a dyn ProcessRunner,
    environment: &'a GitEnvironment,
    pr: &'a dyn PullRequestTransport,
    cancel: &'a CancellationToken,
}

/// How one publication reaches its registry and its external parents.
struct PublishTarget<'a> {
    registry: Option<PinnedRoot>,
    local_only: bool,
    external: Option<&'a (dyn ExternalResolver + Sync)>,
}

async fn publish_with_registry(
    request: &PublishRequest,
    clock: &dyn Clock,
    runner: &dyn ProcessRunner,
    environment: &GitEnvironment,
    pr: &dyn PullRequestTransport,
    registry: Option<PinnedRoot>,
    cancel: &CancellationToken,
) -> Result<PublishRecord, PublishError> {
    let ports = Ports {
        clock,
        runner,
        environment,
        pr,
        cancel,
    };
    let mode = PublishTarget {
        registry,
        local_only: false,
        external: None,
    };
    publish_with_registry_mode(request, &ports, mode).await
}

async fn publish_with_registry_mode(
    request: &PublishRequest,
    ports: &Ports<'_>,
    target: PublishTarget<'_>,
) -> Result<PublishRecord, PublishError> {
    let PublishTarget {
        registry,
        local_only,
        external,
    } = target;
    let Ports {
        clock,
        runner,
        environment,
        pr,
        cancel,
    } = *ports;
    if !request.dry_run && !request.yes && !request.force {
        return Err(PublishError::ConfirmationRequired);
    }
    if request
        .source_revision
        .as_deref()
        .is_some_and(|revision| !valid_revision(revision))
    {
        return Err(PublishError::InvalidRevision);
    }
    let source = PinnedRoot::open_from_slash(&request.source, false, None)?;
    let synthesized = synthesize::prepare(&source)?;
    let (digest, view) = if let Some(prepared) = &synthesized {
        (prepared.digest.clone(), prepared.view.clone())
    } else {
        let inspected = inspect_pinned_package(source.root())?;
        let digest = inspected.digest().to_owned();
        let view = inspected.registry_view(Some(&digest))?;
        (digest, view)
    };
    if request
        .trusted_digest
        .as_deref()
        .is_some_and(|trusted| trusted != digest)
        || view.integrity != IntegrityStatus::Verified
    {
        return Err(PublishError::DigestMismatch);
    }
    let publication = PublicationRecord::new(&view.name, &request.registry_id, &digest)?;
    let mut issues = Vec::new();
    let mut warnings = Vec::new();
    for workflow in &view.workflows {
        let path = workflow.path.join("workflow.json");
        let path = path.to_str().ok_or(noko_fsafe::FsafeError::InvalidPath)?;
        let bytes = source.root().read_file(path, 16 * 1024 * 1024)?;
        let metadata = decode_workflow_loop(&bytes)?;
        issues.extend(loop_readiness_issues(metadata.as_ref()));
        warnings.extend(loop_notification_warnings(metadata.as_ref()));
    }
    source.require_configured_path_identity()?;
    // Reinspect after readiness reads so the returned digest binds the same
    // source state as the readiness result.
    if source_digest(&source, synthesized.is_some())? != digest {
        return Err(PublishError::DigestMismatch);
    }
    let backends = backends::infer(
        source.root(),
        &view,
        external.map(|resolver| resolver as &dyn ExternalResolver),
    )?;
    source.require_configured_path_identity()?;
    if source_digest(&source, synthesized.is_some())? != digest {
        return Err(PublishError::DigestMismatch);
    }
    let valid = issues.is_empty();
    issues.extend(warnings);
    let mut projections =
        projections::render(request, &view, &publication, &issues, valid, &backends)?;
    let mut commit_sha = None;
    let mut pr_url = None;
    let revision = if request.dry_run {
        request.source_revision.clone()
    } else {
        let registry = match registry {
            Some(pinned) => pinned,
            None => PinnedRoot::open_from_slash(&request.registry_root, false, None)?,
        };
        registry.require_configured_path_identity()?;
        let has_git = match crate::registries::stat_optional(registry.root(), ".git")? {
            None => false,
            Some(info) if info.info.kind == noko_fsafe::FileKind::Directory => true,
            Some(_) => return Err(noko_fsafe::FsafeError::NotDirectory.into()),
        };
        let local_git = if has_git && local_only {
            Some(local_git::prepare(request, runner, environment, cancel).await?)
        } else {
            None
        };
        let git = if has_git && !local_only {
            Some(transport::prepare(request, runner, environment, cancel).await?)
        } else {
            None
        };
        // Do not start mutating the registry for an already cancelled caller.
        if cancel.is_cancelled() {
            return Err(GitHubError::Cancelled.into());
        }
        let local = local::publish_local(
            request,
            &source,
            registry,
            &publication,
            &projections,
            synthesized.as_ref(),
        )?;
        if let Some((executable, revision)) = git {
            let outcome = transport::finish(
                request,
                runner,
                &executable,
                pr,
                &crate::index::package_filesystem_key(&publication.package_name),
                &local,
                cancel,
            )
            .await;
            let (committed, pull_request) = match outcome {
                Ok(outcome) => outcome,
                Err(error @ PublishError::BeforeAdd(_)) => {
                    local.rollback()?;
                    return Err(error);
                }
                Err(error) => return Err(error),
            };
            let committed_for_error = committed.clone();
            commit_sha = Some(committed);
            pr_url = pull_request;
            let branch = if request.mode == PublishMode::PullRequest {
                format!(
                    "noko/publish-{}",
                    crate::index::package_filesystem_key(&publication.package_name)
                )
            } else {
                request.branch.clone()
            };
            let finalize = (|| {
                projections::set_transport_outcome(
                    &mut projections,
                    &publication,
                    commit_sha.as_deref(),
                    pr_url.as_deref(),
                )?;
                let path = format!(
                    "package-registry/{}.json",
                    crate::index::package_filesystem_key(&publication.package_name)
                );
                let bytes = projections
                    .get(&path)
                    .ok_or(noko_fsafe::FsafeError::IdentityChanged)?;
                local.finalize_projection(bytes)?;
                local.finish()
            })();
            finalize.map_err(|source| PublishError::PostPushFailure {
                branch,
                commit_sha: committed_for_error,
                pr_url: pr_url.clone(),
                source: Box::new(source),
            })?;
            Some(revision)
        } else {
            local.finish()?;
            if let Some(executable) = local_git {
                commit_sha = Some(
                    local_git::finish(request, runner, &executable, &publication, cancel).await?,
                );
            }
            request.source_revision.clone()
        }
    };
    Ok(PublishRecord {
        publication,
        dry_run: request.dry_run,
        valid,
        timestamp: clock.now(),
        git_revision: revision,
        commit_sha,
        pr_url,
        projections,
    })
}

fn source_digest(source: &PinnedRoot, synthesized: bool) -> Result<String, PublishError> {
    if synthesized {
        synthesize::prepare(source)?
            .map(|value| value.digest)
            .ok_or(PublishError::DigestMismatch)
    } else {
        Ok(inspect_pinned_package(source.root())?.digest().to_owned())
    }
}
