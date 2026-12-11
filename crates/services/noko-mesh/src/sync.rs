//! Workspace synchronization policy helpers.
//!
//! The transport must bind artifact locations and checkout mappings before a
//! workspace can be materialized.

use std::{
    io,
    path::{Path, PathBuf},
};

use noko_sandbox::SandboxPolicy;
use noko_tasks::WorkspaceSyncMode;

/// Reject sync modes that have not been implemented for delegated workspaces.
pub fn validate_sync_mode(mode: WorkspaceSyncMode) -> io::Result<()> {
    match mode {
        WorkspaceSyncMode::GitRemoteRef => Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "remote Git ref workspace synchronization is unsupported",
        )),
        WorkspaceSyncMode::GitBundleDelta | WorkspaceSyncMode::PreSyncedCheckout => Ok(()),
    }
}

/// Add the Git metadata that a drone must not modify to its sandbox policy.
///
/// The paths must already exist so that all supported sandbox backends can
/// enforce the deny rules. The caller must validate and launch this policy
/// using `noko_sandbox`; constructing the policy alone provides no isolation.
pub fn protect_git_metadata(
    policy: &mut SandboxPolicy,
    common_dir: &Path,
    checkout_git_dir: &Path,
) -> io::Result<()> {
    if !common_dir.is_absolute() || !checkout_git_dir.is_absolute() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Git metadata paths must be absolute",
        ));
    }
    let paths = [
        common_dir.join("config"),
        common_dir.join("config.worktree"),
        common_dir.join("hooks"),
        common_dir.join("info"),
        checkout_git_dir.join("config"),
    ];
    for (index, path) in paths.iter().enumerate() {
        let metadata = std::fs::symlink_metadata(path)?;
        if metadata.file_type().is_symlink() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Git metadata path is a symlink",
            ));
        }
        let directory = index == 2 || index == 3;
        if (directory && !metadata.is_dir()) || (!directory && !metadata.is_file()) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid Git metadata target type",
            ));
        }
        #[cfg(unix)]
        if !directory {
            use std::os::unix::fs::MetadataExt;
            if metadata.nlink() != 1 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Git metadata file has hard links",
                ));
            }
        }
    }
    for path in paths {
        if !policy.deny_write_paths.contains(&path) {
            policy.deny_write_paths.push(path);
        }
    }
    Ok(())
}

/// Execute a command in a sandbox that protects shared Git metadata.
///
/// The caller must supply a policy granting only the paths required by the
/// command. Unsupported backends fail closed rather than running unconfined.
pub async fn run_metadata_protected(
    policy: &SandboxPolicy,
    host: &noko_sandbox::HostPaths,
    common_dir: &Path,
    checkout_git_dir: &Path,
    command: noko_procrun::CommandSpec,
) -> io::Result<noko_procrun::RunResult> {
    let mut protected = policy.clone();
    protect_git_metadata(&mut protected, common_dir, checkout_git_dir)?;
    let runner = noko_procrun::SystemProcessRunner;
    let cancel = tokio_util::sync::CancellationToken::new();
    match protected.backend {
        noko_sandbox::SandboxBackend::Seatbelt => {
            noko_sandbox::run_seatbelt(&protected, host, command, &runner, cancel)
                .await
                .map_err(io::Error::other)
        }
        noko_sandbox::SandboxBackend::Bubblewrap => {
            noko_sandbox::run_bubblewrap(&protected, host, command, &runner, cancel)
                .await
                .map_err(io::Error::other)
        }
        noko_sandbox::SandboxBackend::Auto => {
            #[cfg(target_os = "macos")]
            {
                noko_sandbox::run_seatbelt(&protected, host, command, &runner, cancel)
                    .await
                    .map_err(io::Error::other)
            }
            #[cfg(not(target_os = "macos"))]
            {
                noko_sandbox::run_bubblewrap(&protected, host, command, &runner, cancel)
                    .await
                    .map_err(io::Error::other)
            }
        }
        noko_sandbox::SandboxBackend::Container => Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "sandbox backend cannot enforce Git metadata protection",
        )),
    }
}

/// Default maximum size of an exported Git bundle (256 MiB).
pub const DEFAULT_MAX_WORKSPACE_BYTES: u64 = 256 * 1024 * 1024;

/// Main-side exporter with explicit repository and sandbox configuration.
///
/// Operations are confined by the supplied sandbox policy.
pub struct BundleExporter {
    pub git: std::path::PathBuf,
    pub repository: std::path::PathBuf,
    pub staging: std::path::PathBuf,
    pub policy: SandboxPolicy,
    pub host: noko_sandbox::HostPaths,
    pub deny_globs: Vec<String>,
    pub max_workspace_bytes: u64,
}

impl crate::delegate_main::WorkspaceExporter for BundleExporter {
    fn export<'a>(
        &'a self,
        plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
    ) -> crate::identity::BoxFuture<'a, io::Result<crate::delegate_main::WorkspaceArtifacts>> {
        Box::pin(async move {
            use crate::rpc::{WorkspaceMode, WorkspaceSpec};
            use noko_orchestrator::caps::WorkspaceSnapshot;
            let (mode, base) = match &plan.workspace {
                WorkspaceSnapshot::None => {
                    return Ok(crate::delegate_main::WorkspaceArtifacts {
                        spec: WorkspaceSpec {
                            mode: WorkspaceMode::None,
                            base_commit: None,
                            has_patch: false,
                        },
                        bundle_path: None,
                        patch_path: None,
                    });
                }
                WorkspaceSnapshot::Remote { mode, base_commit } => (*mode, base_commit),
                WorkspaceSnapshot::Worktree { base_commit, .. } => {
                    (WorkspaceSyncMode::GitBundleDelta, base_commit)
                }
                WorkspaceSnapshot::Local { .. } => {
                    return Err(io::Error::new(
                        io::ErrorKind::Unsupported,
                        "workspace base commit required",
                    ));
                }
            };
            validate_sync_mode(mode)?;
            if !matches!(base.len(), 40 | 64) || !base.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "invalid base commit",
                ));
            }
            let stage = self
                .staging
                .join(plan.drone_id.to_string())
                .join(u64::from(plan.attempt).to_string());
            // A resumed delegation re-exports the same plan. Discard incomplete or
            // previously generated artifacts before rebuilding its snapshot.
            match std::fs::remove_dir_all(&stage) {
                Ok(()) => {}
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error),
            }
            std::fs::create_dir_all(&stage)?;
            let source = match &plan.workspace {
                WorkspaceSnapshot::Worktree { path, .. } => path.as_path(),
                _ => self.repository.as_path(),
            };
            let repo = source.canonicalize()?;
            let bundle = stage.join("base.bundle");
            if mode == WorkspaceSyncMode::GitBundleDelta {
                let bare = stage.join("base.git");
                git_run(
                    &self.git,
                    &self.policy,
                    &self.host,
                    &stage,
                    &["init".into(), "--bare".into(), path_arg(&bare)?],
                    false,
                )
                .await?;
                git_run(
                    &self.git,
                    &self.policy,
                    &self.host,
                    &stage,
                    &[
                        "-C".into(),
                        path_arg(&bare)?,
                        "fetch".into(),
                        path_arg(&repo)?,
                        format!("{base}:refs/heads/base"),
                    ],
                    false,
                )
                .await?;
                git_run(
                    &self.git,
                    &self.policy,
                    &self.host,
                    &stage,
                    &[
                        "-C".into(),
                        path_arg(&bare)?,
                        "bundle".into(),
                        "create".into(),
                        path_arg(&bundle)?,
                        "refs/heads/base".into(),
                    ],
                    false,
                )
                .await?;
                if std::fs::metadata(&bundle)?.len() > self.max_workspace_bytes {
                    std::fs::remove_dir_all(&stage)?;
                    return Err(io::Error::other(WorkspaceTooLarge));
                }
            }
            if self
                .deny_globs
                .iter()
                .any(|g| g.is_empty() || g.starts_with(':'))
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "invalid deny glob",
                ));
            }
            let mut args: Vec<String> = [
                "-C",
                &path_arg(&repo)?,
                "diff",
                "--binary",
                "--no-ext-diff",
                "--no-textconv",
                "--no-color",
                "--src-prefix=a/",
                "--dst-prefix=b/",
                "--no-relative",
                base,
                "--",
                ".",
                ":(exclude,glob)**/.env*",
            ]
            .iter()
            .map(|s| (*s).to_owned())
            .collect();
            args.extend(
                self.deny_globs
                    .iter()
                    .map(|g| format!(":(exclude,glob){g}")),
            );
            let patch = git_run(&self.git, &self.policy, &self.host, &stage, &args, false).await?;
            let patch_path = if patch.is_empty() {
                None
            } else {
                let path = stage.join("dirty.patch");
                std::fs::write(&path, patch)?;
                Some(path)
            };
            let result_mode = match mode {
                WorkspaceSyncMode::GitBundleDelta => WorkspaceMode::GitBundleDelta,
                WorkspaceSyncMode::PreSyncedCheckout => WorkspaceMode::PreSyncedCheckout,
                WorkspaceSyncMode::GitRemoteRef => unreachable!(),
            };
            Ok(crate::delegate_main::WorkspaceArtifacts {
                spec: WorkspaceSpec {
                    mode: result_mode,
                    base_commit: Some(base.clone()),
                    has_patch: patch_path.is_some(),
                },
                bundle_path: (mode == WorkspaceSyncMode::GitBundleDelta).then_some(bundle),
                patch_path,
            })
        })
    }
    fn stage_result(&self, bytes: &[u8]) -> io::Result<PathBuf> {
        noko_fsafe::ensure_private_dir(&self.staging, &Default::default())
            .map_err(io::Error::other)?;
        let root = noko_fsafe::Root::open(&self.staging, true, None).map_err(io::Error::other)?;
        let name = format!("result-{}", uuid::Uuid::now_v7());
        root.publish_seed(&name, bytes).map_err(io::Error::other)?;
        Ok(self.staging.join(name))
    }
    fn import_result<'a>(
        &'a self,
        task: &'a str,
        patch_artifact: &'a Path,
    ) -> crate::identity::BoxFuture<'a, io::Result<()>> {
        Box::pin(async move {
            let id = checked_id(task)?;
            let args = vec![
                "-C".into(),
                path_arg(&self.repository)?,
                "fetch".into(),
                path_arg(patch_artifact)?,
                format!("noko/drone-{id}:refs/noko/drones/{id}"),
            ];
            std::fs::create_dir_all(&self.staging)?;
            let mut policy = self.policy.clone();
            policy.read_paths.push(self.repository.clone());
            policy.read_paths.push(patch_artifact.canonicalize()?);
            policy.write_paths = vec![self.staging.clone(), self.repository.join(".git")];
            git_run(&self.git, &policy, &self.host, &self.staging, &args, true).await?;
            Ok(())
        })
    }
}

fn path_arg(path: &Path) -> io::Result<String> {
    path.to_str()
        .map(str::to_owned)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "non-UTF-8 path"))
}

fn checked_id(task: &str) -> io::Result<String> {
    if let Ok(id) = task.parse::<crate::ids::MeshTaskId>() {
        return Ok(id.drone.to_string());
    }
    if task.is_empty()
        || task.len() > 255
        || task == "."
        || task == ".."
        || task
            .chars()
            .any(|c| c.is_control() || c == '/' || c == '\\')
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid task identifier",
        ));
    }
    if let Ok(id) = uuid::Uuid::parse_str(task) {
        return Ok(id.to_string());
    }
    let hash = ring::digest::digest(&ring::digest::SHA256, task.as_bytes());
    let mut bytes = [0_u8; 16];
    bytes.copy_from_slice(&hash.as_ref()[..16]);
    Ok(uuid::Uuid::from_bytes(bytes).to_string())
}

async fn git_run(
    git: &Path,
    policy: &SandboxPolicy,
    host: &noko_sandbox::HostPaths,
    dir: &Path,
    args: &[String],
    bundle_path: bool,
) -> io::Result<Vec<u8>> {
    let mut command = noko_procrun::CommandSpec::new(git);
    command.inherit_env = false;
    command.env = vec![
        ("GIT_CONFIG_NOSYSTEM".into(), "1".into()),
        ("GIT_TERMINAL_PROMPT".into(), "0".into()),
        ("PATH".into(), "/usr/bin:/bin".into()),
    ];
    command.args = vec!["-c".into(), "core.hooksPath=/dev/null".into()];
    if bundle_path {
        command
            .args
            .extend(["-c".into(), "protocol.file.allow=always".into()]);
    }
    command.args.extend_from_slice(args);
    command.dir = Some(dir.to_path_buf());
    let mut confined = policy.clone();
    confined.working_dir = dir.to_path_buf();
    confined.environment.clear();
    confined
        .environment
        .insert("GIT_CONFIG_GLOBAL".into(), "/dev/null".into());
    confined
        .environment
        .insert("GIT_CONFIG_NOSYSTEM".into(), "1".into());
    confined
        .environment
        .insert("GIT_TERMINAL_PROMPT".into(), "0".into());
    let runner = noko_procrun::SystemProcessRunner;
    let cancel = tokio_util::sync::CancellationToken::new();
    let result = match confined.backend {
        noko_sandbox::SandboxBackend::Seatbelt => {
            noko_sandbox::run_seatbelt(&confined, host, command, &runner, cancel)
                .await
                .map_err(io::Error::other)?
        }
        noko_sandbox::SandboxBackend::Bubblewrap => {
            noko_sandbox::run_bubblewrap(&confined, host, command, &runner, cancel)
                .await
                .map_err(io::Error::other)?
        }
        noko_sandbox::SandboxBackend::Auto => {
            #[cfg(target_os = "macos")]
            {
                noko_sandbox::run_seatbelt(&confined, host, command, &runner, cancel)
                    .await
                    .map_err(io::Error::other)?
            }
            #[cfg(not(target_os = "macos"))]
            {
                noko_sandbox::run_bubblewrap(&confined, host, command, &runner, cancel)
                    .await
                    .map_err(io::Error::other)?
            }
        }
        noko_sandbox::SandboxBackend::Container => {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "sandbox backend unsupported",
            ));
        }
    };
    if result.signaled || result.truncated {
        return Err(io::Error::other(
            "git execution was interrupted or truncated",
        ));
    }
    if result.exit_code != 0 {
        return Err(io::Error::other(GitCommandFailure(
            String::from_utf8_lossy(&result.stderr).into_owned(),
        )));
    }
    Ok(result.stdout)
}

/// Bundle size exceeds the configured transfer limit.
#[derive(Debug, thiserror::Error)]
#[error("WorkspaceTooLarge")]
pub struct WorkspaceTooLarge;

#[derive(Debug, thiserror::Error)]
#[error("git failed: {0}")]
struct GitCommandFailure(String);

/// Sub-side configuration for staged artifacts and optional pre-synced checkout.
pub struct BundleImporter {
    pub git: PathBuf,
    pub app_root: PathBuf,
    pub artifact_dir: PathBuf,
    pub checkout: Option<PathBuf>,
    /// Reserved for the launcher to pass the configured shared cache directory.
    pub sccache_dir: Option<PathBuf>,
    pub policy: SandboxPolicy,
    pub host: noko_sandbox::HostPaths,
}

/// The requested base commit is not available in the configured checkout.
#[derive(Debug, thiserror::Error)]
#[error("MissingBaseCommit")]
pub struct MissingBaseCommit;

impl crate::delegate_sub::WorkspaceImporter for BundleImporter {
    fn stage_artifact(
        &self,
        header: &crate::framing::ArtifactHeader,
        bytes: &[u8],
    ) -> io::Result<()> {
        noko_fsafe::ensure_private_dir(&self.artifact_dir, &Default::default())
            .map_err(io::Error::other)?;
        let root =
            noko_fsafe::Root::open(&self.artifact_dir, true, None).map_err(io::Error::other)?;
        if let Ok(existing) = root.read_file(&header.sha256, header.byte_len) {
            if existing == bytes {
                return Ok(());
            }
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "workspace artifact collision",
            ));
        }
        root.publish_seed(&header.sha256, bytes)
            .map_err(io::Error::other)
    }
    fn prepare<'a>(
        &'a self,
        task: &'a str,
        attempt: u64,
        spec: &'a crate::rpc::WorkspaceSpec,
        artifacts: &'a [crate::framing::ArtifactHeader],
    ) -> crate::identity::BoxFuture<'a, io::Result<PathBuf>> {
        Box::pin(async move {
            use crate::{framing::ArtifactPurpose, rpc::WorkspaceMode};
            if spec.mode == WorkspaceMode::None {
                if spec.has_patch || !artifacts.is_empty() {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        "unexpected workspace artifacts",
                    ));
                }
                return Ok(PathBuf::new());
            }
            let id = checked_id(task)?;
            let base = spec.base_commit.as_deref().ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidInput, "missing base commit")
            })?;
            if !matches!(base.len(), 40 | 64) || !base.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "invalid base commit",
                ));
            }
            let workspace = self
                .app_root
                .join("mesh/workspaces")
                .join(&id)
                .join(attempt.to_string());
            std::fs::create_dir_all(&workspace)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&workspace, std::fs::Permissions::from_mode(0o700))?;
            }
            let workspace = workspace.canonicalize()?;
            let mut policy = self.policy.clone();
            policy.write_paths = vec![workspace.clone()];
            policy.read_paths.push(self.artifact_dir.clone());
            match spec.mode {
                WorkspaceMode::GitBundleDelta => {
                    let header = artifacts
                        .iter()
                        .find(|h| h.purpose == ArtifactPurpose::Bundle)
                        .ok_or_else(|| {
                            io::Error::new(io::ErrorKind::NotFound, "bundle artifact missing")
                        })?;
                    let bundle = verified_artifact(&self.artifact_dir, task, attempt, header)?;
                    let args = vec![
                        "clone".into(),
                        "--no-checkout".into(),
                        path_arg(&bundle)?,
                        path_arg(&workspace)?,
                    ];
                    git_run(&self.git, &policy, &self.host, &workspace, &args, true).await?;
                    git_run(
                        &self.git,
                        &policy,
                        &self.host,
                        &workspace,
                        &[
                            "checkout".into(),
                            "-b".into(),
                            format!("noko/drone-{id}"),
                            base.into(),
                        ],
                        false,
                    )
                    .await?;
                }
                WorkspaceMode::PreSyncedCheckout => {
                    let checkout = self.checkout.as_ref().ok_or_else(|| {
                        io::Error::new(io::ErrorKind::NotFound, "checkout mapping missing")
                    })?;
                    policy.read_paths.push(checkout.clone());
                    // Distinguish a malformed checkout from a missing commit.
                    let git_dir_output = git_run(
                        &self.git,
                        &policy,
                        &self.host,
                        &workspace,
                        &[
                            "-C".into(),
                            path_arg(checkout)?,
                            "rev-parse".into(),
                            "--absolute-git-dir".into(),
                        ],
                        false,
                    )
                    .await?;
                    let git_dir_text = std::str::from_utf8(&git_dir_output)
                        .map_err(io::Error::other)?
                        .trim();
                    let checkout_git_dir = PathBuf::from(git_dir_text).canonicalize()?;
                    let common_output = git_run(
                        &self.git,
                        &policy,
                        &self.host,
                        &workspace,
                        &[
                            "-C".into(),
                            path_arg(checkout)?,
                            "rev-parse".into(),
                            "--git-common-dir".into(),
                        ],
                        false,
                    )
                    .await?;
                    let common_text = std::str::from_utf8(&common_output)
                        .map_err(io::Error::other)?
                        .trim();
                    let git_dir = checkout.join(common_text).canonicalize()?;
                    let check = git_run(
                        &self.git,
                        &policy,
                        &self.host,
                        &workspace,
                        &[
                            "-C".into(),
                            path_arg(checkout)?,
                            "cat-file".into(),
                            "-e".into(),
                            format!("{base}^{{commit}}"),
                        ],
                        false,
                    )
                    .await;
                    if let Err(error) = check {
                        if error
                            .get_ref()
                            .is_some_and(|cause| cause.is::<GitCommandFailure>())
                        {
                            std::fs::remove_dir(&workspace)?;
                            return Err(io::Error::new(io::ErrorKind::NotFound, MissingBaseCommit));
                        }
                        return Err(error);
                    }
                    // D-P7-GIT-EXEC-HARDEN: pre-creating these empty deny
                    // targets in the user's checkout is intentional.
                    // An empty config.worktree does not set Git configuration.
                    let config_worktree = git_dir.join("config.worktree");
                    if !config_worktree.exists() {
                        std::fs::OpenOptions::new()
                            .write(true)
                            .create_new(true)
                            .open(config_worktree)?;
                    }
                    for name in ["hooks", "info"] {
                        std::fs::create_dir_all(git_dir.join(name))?;
                    }
                    let checkout_config = checkout_git_dir.join("config");
                    if !checkout_config.exists() {
                        std::fs::OpenOptions::new()
                            .write(true)
                            .create_new(true)
                            .open(checkout_config)?;
                    }
                    policy.write_paths.push(git_dir.clone());
                    policy.write_paths.push(
                        workspace
                            .parent()
                            .ok_or_else(|| io::Error::other("missing workspace parent"))?
                            .to_path_buf(),
                    );
                    protect_git_metadata(&mut policy, &git_dir, &checkout_git_dir)?;
                    // A retry uses the same branch. Remove older worktrees before
                    // recreating it, without touching unrelated drone workspaces.
                    let attempts = workspace
                        .parent()
                        .ok_or_else(|| io::Error::other("missing workspace parent"))?;
                    let checkout_arg = path_arg(checkout)?;
                    git_run(
                        &self.git,
                        &policy,
                        &self.host,
                        &workspace,
                        &[
                            "-C".into(),
                            checkout_arg.clone(),
                            "worktree".into(),
                            "prune".into(),
                        ],
                        false,
                    )
                    .await?;
                    let registered = git_run(
                        &self.git,
                        &policy,
                        &self.host,
                        &workspace,
                        &[
                            "-C".into(),
                            checkout_arg.clone(),
                            "worktree".into(),
                            "list".into(),
                            "--porcelain".into(),
                            "-z".into(),
                        ],
                        false,
                    )
                    .await?;
                    for entry in std::fs::read_dir(attempts)? {
                        let entry = entry?;
                        let name = entry.file_name();
                        let Some(name) = name.to_str() else { continue };
                        if name.parse::<u64>().is_err() || entry.path() == workspace {
                            continue;
                        }
                        let stale = entry.path();
                        let stale_arg = path_arg(&stale)?;
                        let registered_path = format!("worktree {stale_arg}");
                        if registered
                            .split(|byte| *byte == 0)
                            .any(|item| item == registered_path.as_bytes())
                        {
                            git_run(
                                &self.git,
                                &policy,
                                &self.host,
                                &workspace,
                                &[
                                    "-C".into(),
                                    checkout_arg.clone(),
                                    "worktree".into(),
                                    "remove".into(),
                                    "--force".into(),
                                    stale_arg,
                                ],
                                false,
                            )
                            .await?;
                        } else if entry.file_type()?.is_dir() {
                            std::fs::remove_dir_all(stale)?;
                        } else {
                            return Err(io::Error::new(
                                io::ErrorKind::InvalidData,
                                "stale attempt is not a directory",
                            ));
                        }
                        let metadata = entry.path().with_file_name(format!("{name}.meta"));
                        match std::fs::remove_dir_all(metadata) {
                            Ok(()) => {}
                            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                            Err(error) => return Err(error),
                        }
                    }
                    let branch = format!("noko/drone-{id}");
                    let branches = git_run(
                        &self.git,
                        &policy,
                        &self.host,
                        &workspace,
                        &[
                            "-C".into(),
                            checkout_arg.clone(),
                            "branch".into(),
                            "--list".into(),
                            branch.clone(),
                        ],
                        false,
                    )
                    .await?;
                    if !branches.is_empty() {
                        git_run(
                            &self.git,
                            &policy,
                            &self.host,
                            &workspace,
                            &[
                                "-C".into(),
                                checkout_arg,
                                "branch".into(),
                                "-D".into(),
                                branch,
                            ],
                            false,
                        )
                        .await?;
                    }
                    let args = vec![
                        "-C".into(),
                        path_arg(checkout)?,
                        "worktree".into(),
                        "add".into(),
                        "-b".into(),
                        format!("noko/drone-{id}"),
                        path_arg(&workspace)?,
                        base.into(),
                    ];
                    git_run(&self.git, &policy, &self.host, &workspace, &args, false).await?;
                }
                WorkspaceMode::None => {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        "workspace mode is none",
                    ));
                }
            }
            if spec.has_patch {
                let header = artifacts
                    .iter()
                    .find(|h| h.purpose == ArtifactPurpose::Patch)
                    .ok_or_else(|| {
                        io::Error::new(io::ErrorKind::NotFound, "patch artifact missing")
                    })?;
                let patch = verified_artifact(&self.artifact_dir, task, attempt, header)?;
                git_run(
                    &self.git,
                    &policy,
                    &self.host,
                    &workspace,
                    &["apply".into(), "--index".into(), path_arg(&patch)?],
                    false,
                )
                .await?;
            }
            let metadata = workspace.with_file_name(format!("{attempt}.meta"));
            std::fs::create_dir_all(&metadata)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&metadata, std::fs::Permissions::from_mode(0o700))?;
            }
            std::fs::write(metadata.join("base"), base)?;
            Ok(workspace)
        })
    }
    fn read_result_artifact(&self, header: &crate::framing::ArtifactHeader) -> io::Result<Vec<u8>> {
        if header.purpose != crate::framing::ArtifactPurpose::Patch
            || header.byte_len > crate::framing::MeshLimits::default().max_artifact_bytes
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid result artifact",
            ));
        }
        let task: crate::ids::MeshTaskId = header.task_id.parse().map_err(io::Error::other)?;
        let id = task.drone.to_string();
        let metadata = self
            .app_root
            .join("mesh/workspaces")
            .join(id)
            .join(format!("{}.meta", header.attempt_id));
        let root = noko_fsafe::Root::open(&metadata, true, None).map_err(io::Error::other)?;
        let bytes = root
            .read_file("result.bundle", header.byte_len)
            .map_err(io::Error::other)?;
        let hash: String = ring::digest::digest(&ring::digest::SHA256, &bytes)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        if bytes.len() as u64 != header.byte_len || hash != header.sha256 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "result artifact digest mismatch",
            ));
        }
        Ok(bytes)
    }
    fn result_patch<'a>(
        &'a self,
        task: &'a str,
        attempt: u64,
        workspace: &'a Path,
    ) -> crate::identity::BoxFuture<'a, io::Result<Option<crate::framing::ArtifactHeader>>> {
        Box::pin(async move {
            let id = checked_id(task)?;
            let expected = self
                .app_root
                .join("mesh/workspaces")
                .join(&id)
                .join(attempt.to_string())
                .canonicalize()?;
            if workspace.canonicalize()? != expected {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "workspace mismatch",
                ));
            }
            let metadata = expected
                .with_file_name(format!("{attempt}.meta"))
                .canonicalize()?;
            let base = std::fs::read_to_string(metadata.join("base"))?;
            if !matches!(base.len(), 40 | 64) || !base.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "invalid base commit",
                ));
            }
            let result = metadata.join("result.bundle");
            let mut policy = self.policy.clone();
            policy.write_paths = vec![expected.clone(), metadata];
            if let Some(checkout) = &self.checkout {
                policy.read_paths.push(checkout.canonicalize()?);
            }
            let range = format!("{base}..noko/drone-{id}");
            let count = git_run(
                &self.git,
                &policy,
                &self.host,
                &expected,
                &["rev-list".into(), "--count".into(), range.clone()],
                false,
            )
            .await?;
            let count = std::str::from_utf8(&count)
                .ok()
                .and_then(|value| value.trim().parse::<u64>().ok())
                .ok_or_else(|| {
                    io::Error::new(io::ErrorKind::InvalidData, "invalid commit count")
                })?;
            if count == 0 {
                return Ok(None);
            }
            git_run(
                &self.git,
                &policy,
                &self.host,
                &expected,
                &["bundle".into(), "create".into(), path_arg(&result)?, range],
                false,
            )
            .await?;
            let bytes = std::fs::read(&result)?;
            let sha256 = ring::digest::digest(&ring::digest::SHA256, &bytes)
                .as_ref()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect();
            Ok(Some(crate::framing::ArtifactHeader {
                purpose: crate::framing::ArtifactPurpose::Patch,
                task_id: task.into(),
                attempt_id: attempt,
                sha256,
                byte_len: bytes.len() as u64,
                media_type: "application/x-git-bundle".into(),
            }))
        })
    }
}

fn verified_artifact(
    dir: &Path,
    task: &str,
    attempt: u64,
    header: &crate::framing::ArtifactHeader,
) -> io::Result<PathBuf> {
    if header.task_id != task
        || header.attempt_id != attempt
        || header.sha256.len() != 64
        || !header.sha256.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid artifact binding",
        ));
    }
    let path = dir.join(&header.sha256);
    let bytes = std::fs::read(&path)?;
    let hash: String = ring::digest::digest(&ring::digest::SHA256, &bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    if bytes.len() as u64 != header.byte_len || hash != header.sha256 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "artifact digest mismatch",
        ));
    }
    Ok(path)
}
