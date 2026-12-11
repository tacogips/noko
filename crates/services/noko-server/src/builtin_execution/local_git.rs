//! Operator opt-in git authority for one local run.
//!
//! Commit reuses the journaled finalization host. Push is a separate opt-in and
//! never forces. Neither changes the repository's configuration or invents an
//! author: the identity is the repository's own `user.name` and `user.email`.
use super::git_commit::Authority;
use noko_adapter::{
    git_commit_host::GitCommitHost, git_process_bridge::GitProcessBridge,
    workflow_plugin::owned::GitCommitPort,
};
use noko_gitexec::{
    CommitGrantCandidate, ConfigBinding, HostCommitIdentity, RepositoryLayout, TrustedGitExecutable,
};
use noko_procrun::{CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult};
use noko_session::{
    AdapterError, AdapterFuture, GitAttemptRecord, GitDisposition, GitFinalizeOutcome,
    MessageLifecycleStatus, PluginAuthoredContext, PluginDispatchContext, PluginExecutionRequest,
};
use noko_store_sqlite::SqliteStore;
use serde_json::{Map, Value, json};
use std::{
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
    sync::Arc,
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

mod cancel;
#[cfg(test)]
mod guard_tests;
mod push;
mod transport_admission;
mod user_config;

pub(super) use cancel::bind_cancellation;

const MAX_FILES: usize = 2048;
const MAX_MESSAGE: usize = 4096;
// The largest bound the commit grant accepts; a loaded host can exceed two minutes.
const TIMEOUT: Duration = Duration::from_secs(300);

/// What the operator asked for. Every field comes from the trusted CLI host.
pub struct LocalGitRequest<'a> {
    pub workflow: &'a str,
    /// The run's working directory; it must be a repository's top level.
    pub working_dir: &'a Path,
    /// Private host state, outside the repository.
    pub app_root: &'a Path,
    /// Host environment. Only `PATH` locates git; `HOME`, `PATH`,
    /// `SSH_AUTH_SOCK`, `XDG_CONFIG_HOME` and `GH_CONFIG_DIR` reach a push, for
    /// SSH and credential helpers.
    pub environment: Vec<(String, String)>,
    /// The separate push opt-in.
    pub allow_push: bool,
    /// Test hosts only: permit a push to a local bare repository.
    pub allow_local_remotes: bool,
    /// Test hosts only: run commit plumbing with these hooks, to slow git down.
    pub test_hooks: Option<PathBuf>,
}

/// Why a requested git grant cannot be composed.
#[derive(Debug, thiserror::Error)]
pub enum LocalGitError {
    #[error(
        "git grant requires the run's working directory to be the top level of a git \
         repository: {0}"
    )]
    Repository(String),
    #[error(
        "git grant refuses this repository's configuration: only core, extensions, remote, \
         branch and user settings are supported"
    )]
    Configuration,
    #[error(
        "git grant requires user.name and user.email in the repository's own git config \
         (git config user.name ...; git config user.email ...); Noko never sets or invents them"
    )]
    Identity,
    #[error("git grant could not read the global and system git configuration for push")]
    UserConfiguration,
    #[error("git grant could not admit a git executable")]
    Executable,
    #[error("git grant could not prepare private host state outside the repository")]
    State,
}

/// An admitted repository and the operations the operator enabled on it.
#[derive(Clone)]
pub struct LocalGitGrant {
    workflow: String,
    repository: PathBuf,
    common_dir: PathBuf,
    identity: HostCommitIdentity,
    git: TrustedGitExecutable,
    git_path: PathBuf,
    state_root: PathBuf,
    bridge: Arc<GitProcessBridge>,
    environment: Vec<(String, String)>,
    allow_push: bool,
    allow_local_remotes: bool,
    git_dir: PathBuf,
    transport: user_config::UserTransport,
    live: cancel::Live,
}

/// Git runs from the admitted descriptor. macOS cannot execute `/dev/fd/N`, so
/// there the admitted path, rechecked before every invocation, is executed.
struct AdmittedGitRunner {
    git: PathBuf,
    live: cancel::Live,
    test_hooks: Option<PathBuf>,
}

impl AdmittedGitRunner {
    fn rewrite(&self, mut spec: CommandSpec) -> CommandSpec {
        if cfg!(target_os = "macos") && spec.path == Path::new("/dev/fd/3") {
            spec.path.clone_from(&self.git);
            spec.extra_files.clear();
        }
        if let Some(hooks) = &self.test_hooks {
            for argument in &mut spec.args {
                if argument.starts_with("core.hooksPath=") {
                    *argument = format!("core.hooksPath={}", hooks.display());
                }
            }
        }
        spec
    }
}

impl ProcessRunner for AdmittedGitRunner {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move { self.run_with_shutdown(spec, cancel).await.result })
    }
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            self.live.start();
            let report = noko_procrun::SystemProcessRunner
                .run_with_shutdown(self.rewrite(spec), cancel)
                .await;
            self.live.settle(&report);
            report
        })
    }
    fn run_with_owner<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
        observer: Arc<dyn Fn(noko_procrun::UnverifiedProcess) + Send + Sync>,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            self.live.start();
            let report = noko_procrun::SystemProcessRunner
                .run_with_owner(self.rewrite(spec), cancel, observer)
                .await;
            self.live.settle(&report);
            report
        })
    }
}

impl LocalGitGrant {
    /// The environment added to [`git_command`] for every push process: the
    /// user's allowlisted transport settings, still with their files unread.
    fn push_environment(&self) -> Vec<(String, String)> {
        let mut environment = self.environment.clone();
        environment.extend(self.transport.environment());
        environment
    }
}

/// A bounded git command with no inherited environment, hooks or prompts.
fn git_command(git: &Path, repository: &Path, arguments: &[&str]) -> CommandSpec {
    let mut spec = CommandSpec::new(git);
    spec.args = [
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "credential.interactive=never",
        "-c",
        "protocol.ext.allow=never",
    ]
    .iter()
    .chain(arguments)
    .map(|argument| (*argument).to_owned())
    .collect();
    spec.dir = Some(repository.to_owned());
    spec.inherit_env = false;
    spec.env = vec![
        ("GIT_CONFIG_NOSYSTEM".into(), "1".into()),
        ("GIT_CONFIG_GLOBAL".into(), "/dev/null".into()),
        ("GIT_TERMINAL_PROMPT".into(), "0".into()),
    ];
    spec.deadline = SystemTime::now().checked_add(TIMEOUT).map(Into::into);
    spec.stdout_limit = Some(65536);
    spec.stderr_limit = Some(65536);
    spec.output_limit = Some(131_072);
    spec
}

/// Run a command and return its trimmed output, or `None` unless it succeeded.
async fn output_of(spec: CommandSpec, cancel: CancellationToken) -> Option<String> {
    let result = noko_procrun::SystemProcessRunner
        .run(spec, cancel)
        .await
        .ok()?;
    if result.exit_code != 0 || result.signaled || result.truncated {
        return None;
    }
    Some(String::from_utf8(result.stdout).ok()?.trim_end().to_owned())
}

fn admit_git(environment: &[(String, String)]) -> Option<(TrustedGitExecutable, PathBuf)> {
    let search = environment
        .iter()
        .find(|(key, _)| key == "PATH")
        .map(|(_, value)| value.as_str())
        .unwrap_or_default();
    // The macOS `/usr/bin/git` is a developer-tools shim, so prefer the real binary.
    [PathBuf::from(
        "/Library/Developer/CommandLineTools/usr/bin/git",
    )]
    .into_iter()
    .chain(
        std::env::split_paths(search)
            .filter(|directory| directory.is_absolute())
            .map(|directory| directory.join("git")),
    )
    .chain([PathBuf::from("/usr/bin/git")])
    .filter_map(|path| path.canonicalize().ok())
    .find_map(|path| {
        TrustedGitExecutable::admit(&path)
            .ok()
            .map(|git| (git, path))
    })
}

impl LocalGitGrant {
    /// Admit the repository, its configuration, its identity and a git binary.
    pub async fn prepare(request: LocalGitRequest<'_>) -> Result<Self, LocalGitError> {
        let repository = request
            .working_dir
            .canonicalize()
            .map_err(|_| LocalGitError::Repository("directory is unavailable".into()))?;
        let (git, git_path) = admit_git(&request.environment).ok_or(LocalGitError::Executable)?;
        let query = |arguments: &[&str]| {
            output_of(
                git_command(&git_path, &repository, arguments),
                CancellationToken::new(),
            )
        };
        let not_top = || LocalGitError::Repository(repository.display().to_string());
        let top = query(&["rev-parse", "--show-toplevel"])
            .await
            .ok_or_else(not_top)?;
        if Path::new(&top) != repository {
            return Err(not_top());
        }
        let common_dir = query(&["rev-parse", "--path-format=absolute", "--git-common-dir"])
            .await
            .map(PathBuf::from)
            .ok_or_else(not_top)?;
        let git_dir = query(&["rev-parse", "--absolute-git-dir"])
            .await
            .map(PathBuf::from)
            .ok_or_else(not_top)?;
        let layout = RepositoryLayout::admit(&repository, &common_dir).map_err(|_| not_top())?;
        ConfigBinding::admit(&layout).map_err(|_| LocalGitError::Configuration)?;
        let name = query(&["config", "--local", "--get", "user.name"])
            .await
            .ok_or(LocalGitError::Identity)?;
        let email = query(&["config", "--local", "--get", "user.email"])
            .await
            .ok_or(LocalGitError::Identity)?;
        let seconds = SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .map_err(|_| LocalGitError::State)?
            .as_secs();
        let identity = HostCommitIdentity::from_repository_config(&name, &email, seconds)
            .map_err(|_| LocalGitError::Identity)?;
        let app_root = request
            .app_root
            .canonicalize()
            .map_err(|_| LocalGitError::State)?;
        let state_root = app_root.join("git-finalization");
        if state_root.starts_with(&repository) || repository.starts_with(&state_root) {
            return Err(LocalGitError::State);
        }
        let pool = noko_sandbox::AdmissionPool::new(
            &app_root.join("git-admission"),
            4,
            Duration::from_secs(30),
            Duration::ZERO,
        )
        .map_err(|_| LocalGitError::State)?;
        let transport = if request.allow_push {
            user_config::UserTransport::load(&git_path, &repository, &request.environment)
                .await
                .ok_or(LocalGitError::UserConfiguration)?
        } else {
            Default::default()
        };
        let live = cancel::Live::default();
        Ok(Self {
            git_dir,
            transport,
            live: live.clone(),
            workflow: request.workflow.to_owned(),
            bridge: Arc::new(GitProcessBridge {
                pool: Arc::new(pool),
                runner: Arc::new(AdmittedGitRunner {
                    git: git_path.clone(),
                    live,
                    test_hooks: request.test_hooks,
                }),
                weight: 1,
                operations: Arc::new(tokio::sync::Semaphore::new(1)),
            }),
            repository,
            common_dir,
            identity,
            git,
            git_path,
            state_root,
            environment: request
                .environment
                .into_iter()
                .filter(|(key, _)| {
                    matches!(
                        key.as_str(),
                        "HOME" | "PATH" | "SSH_AUTH_SOCK" | "XDG_CONFIG_HOME" | "GH_CONFIG_DIR"
                    )
                })
                .collect(),
            allow_push: request.allow_push,
            allow_local_remotes: request.allow_local_remotes,
        })
    }

    /// The canonical repository this grant covers.
    #[must_use]
    pub fn repository(&self) -> &Path {
        &self.repository
    }

    /// Credential helpers in the user's git config that fail admission, with the
    /// reason. An HTTPS push that one of them applies to is refused.
    #[must_use]
    pub fn refused_credential_helpers(&self) -> Vec<String> {
        self.transport.rejected_helpers()
    }

    /// Whether the separate push opt-in is present.
    #[must_use]
    pub fn allows_push(&self) -> bool {
        self.allow_push
    }

    fn authority(
        &self,
        owner: &str,
        workflow: &noko_workflow::validate::ValidatedWorkflow,
        store: &Arc<SqliteStore>,
    ) -> Arc<Authority> {
        Arc::new(Authority {
            owner: owner.into(),
            workflow: workflow.clone(),
            pinned: None,
            store: store.clone(),
            authorized_claims: Default::default(),
        })
    }
}

/// Bind the commit port to the authenticated owner and the granted workflow.
pub(super) fn bind_commit(
    grant: Option<&LocalGitGrant>,
    owner: Option<&str>,
    origin: &str,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    store: &Arc<SqliteStore>,
) -> Option<Arc<dyn GitCommitPort>> {
    let (grant, owner) = (grant?, owner?);
    let id = workflow.definition.authored().id.as_str();
    if grant.workflow != id {
        return None;
    }
    let candidate = CommitGrantCandidate::new(
        owner.into(),
        origin.into(),
        id.into(),
        grant.repository.clone(),
        grant.common_dir.clone(),
        None,
        MAX_FILES,
        MAX_MESSAGE,
        TIMEOUT,
        |_, _| false,
    )
    .ok()?;
    Some(Arc::new(LocalCommitPort {
        owner: owner.into(),
        store: store.clone(),
        grant: grant.clone(),
        host: GitCommitHost {
            candidate,
            identity: grant.identity.clone(),
            owner: owner.into(),
            origin: origin.into(),
            workflow: id.into(),
            repository: grant.repository.clone(),
            common_dir: grant.common_dir.clone(),
            state_root: grant.state_root.clone(),
            reserved: vec![grant.repository.clone(), grant.common_dir.clone()],
            git: grant.git.clone(),
            bridge: grant.bridge.clone(),
            authority: grant.authority(owner, workflow, store),
        },
    }))
}

/// Bind the push port only when the operator enabled push.
pub(super) fn bind_push(
    grant: Option<&LocalGitGrant>,
    owner: Option<&str>,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    store: &Arc<SqliteStore>,
) -> Option<Arc<dyn noko_adapter::workflow_plugin::owned::GitTransportPort>> {
    let (grant, owner) = (grant?, owner?);
    if !grant.allow_push || grant.workflow != workflow.definition.authored().id.as_str() {
        return None;
    }
    Some(Arc::new(push::LocalPushPort {
        authority: grant.authority(owner, workflow, store),
        store: store.clone(),
        owner: owner.into(),
        grant: grant.clone(),
    }))
}

/// Render authored `*Template` values against the step's latest input message.
fn render_templates(
    store: &SqliteStore,
    owner: &str,
    route: &str,
    authored: PluginAuthoredContext<'_>,
    context: PluginDispatchContext<'_>,
    keys: &[&str],
) -> Option<Map<String, Value>> {
    let identity = context.execution_identity?;
    let loaded = store
        .load_owned_snapshot_with_admission(&identity.workflow_execution_id, owner)
        .ok()??;
    let latest = loaded
        .snapshot
        .messages
        .iter()
        .filter(|message| {
            &message.to_step_id == context.step_id
                && message.lifecycle_status == MessageLifecycleStatus::Delivered
        })
        .max_by_key(|message| message.created_order)
        .map(|message| message.payload.clone());
    let variables = &loaded.snapshot.variables;
    let input = json!({
        "inbox": {"latest": {"output": {"payload": latest}}},
        "workflowInput": variables.get("workflowInput"),
    });
    let config = authored.config?;
    let selected: Map<String, Value> = keys
        .iter()
        .filter_map(|key| Some(((*key).to_owned(), config.get(*key)?.clone())))
        .collect();
    noko_adapter::workflow_plugin::data::render_config(route, &selected, &input).ok()
}

fn allowed(authored: PluginAuthoredContext<'_>, key: &str) -> bool {
    authored.config.and_then(|config| config.get(key)) == Some(&Value::Bool(true))
}

fn no_effect() -> GitFinalizeOutcome {
    GitFinalizeOutcome {
        output: json!({}),
        disposition: GitDisposition::NoEffect,
    }
}

struct LocalCommitPort {
    owner: String,
    store: Arc<SqliteStore>,
    host: GitCommitHost,
    grant: LocalGitGrant,
}

impl GitCommitPort for LocalCommitPort {
    fn capability_digest(&self, base: &str) -> Result<String, AdapterError> {
        self.host.capability_digest(base)
    }

    fn finalize<'a>(
        &'a self,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
        record: &'a GitAttemptRecord,
    ) -> AdapterFuture<'a, GitFinalizeOutcome> {
        Box::pin(async move {
            if !allowed(authored, "allowCommit") {
                return Ok(no_effect());
            }
            let Some(rendered) = render_templates(
                &self.store,
                &self.owner,
                "noko/git-commit",
                authored,
                context,
                &["commitMessageTemplate", "committedFilesTemplate"],
            ) else {
                return Ok(no_effect());
            };
            let message = rendered
                .get("commitMessageTemplate")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|message| !message.is_empty());
            let files = rendered
                .get("committedFilesTemplate")
                .and_then(|value| serde_json::from_value::<Vec<String>>(value.clone()).ok())
                .filter(|files| !files.is_empty());
            let (Some(message), Some(files)) = (message, files) else {
                return Ok(no_effect());
            };
            let mut request = request.clone();
            request.input = json!({"files": files, "message": message});
            let before = self.grant.before_commit().await;
            let result = self
                .host
                .finalize(&request, authored, context, record)
                .await;
            if request.cancel.is_cancelled() {
                // Do not touch the repository while a git process may remain.
                return Err(AdapterError(if self.grant.live.stopped() {
                    self.grant.cancelled_commit(&before, &files).await
                } else {
                    "git commit cancelled, but a git process was not proven stopped; the \
                     repository was not inspected"
                        .into()
                }));
            }
            let mut outcome = result?;
            let receipt = match &outcome.disposition {
                GitDisposition::Committed { receipt }
                | GitDisposition::Replayed { receipt, .. } => Some(receipt),
                _ => None,
            };
            if let Some(receipt) = receipt {
                let status = if receipt.already_committed {
                    "already-committed"
                } else {
                    "committed"
                };
                outcome.output = json!({"git": {
                    "operation": "commit",
                    "status": status,
                    "commitHash": receipt.candidate,
                    "commitMessage": message,
                    "committedFiles": files,
                }});
            }
            Ok(outcome)
        })
    }
}
