//! Host-provisioned supervised transport; no workflow input supplies authority.
use crate::git_process_bridge::GitProcessBridge;
use noko_gitexec::{
    ApprovedDestination, CommitEvidence, ConfigBinding, DurableTransportResult, GitInvocation,
    GitStateRoot, ProcessTransport, RepositoryIdentity, RepositoryLayout, TransportBinding,
    TransportPolicy, TransportSnapshot, TrustedGitExecutable, finalize_transport_with_bootstrap,
    inspect_transport_snapshot, transport_capability_digest,
};
use noko_session::{AdapterError, GitCommitPredecessorReceipt, GitRoute};
use std::{path::PathBuf, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

/// The host authenticates the attempt, its lineage, snapshot and committed receipt.
/// A successful decision must cover the exact values supplied to this method.
pub trait GitTransportAuthority: Send + Sync {
    fn authorize(&self, intent: &GitTransportIntent) -> bool;
}

/// Values obtained from trusted host state, never directly from authored input.
pub struct GitTransportIntent {
    pub binding: TransportBinding,
    pub snapshot: TransportSnapshot,
    pub committed_receipt_digest: String,
    pub base_capability_digest: String,
    pub grant: VerifiedTransportRepositoryGrant,
}

impl GitTransportIntent {
    /// Create an intent whose snapshot and receipt digest are populated only after
    /// the exact Commit predecessor has been authenticated under repository custody.
    pub fn for_predecessor(
        binding: TransportBinding,
        base_capability_digest: String,
        grant: VerifiedTransportRepositoryGrant,
    ) -> Self {
        Self {
            binding,
            snapshot: TransportSnapshot {
                destination: grant.destination.clone(),
                head: String::new(),
                expected_head: String::new(),
                tracking_ref: String::new(),
                behind: 0,
                parents: Vec::new(),
                has_transport_override: false,
            },
            committed_receipt_digest: String::new(),
            base_capability_digest,
            grant,
        }
    }
}

/// Repository identity admitted by the supervised host under the store lock.
/// Private fields prevent callers from manufacturing repository authority.
#[derive(Clone)]
pub struct VerifiedTransportRepositoryGrant {
    repository: RepositoryIdentity,
    config: ConfigBinding,
    git: TrustedGitExecutable,
    helper: TrustedGitExecutable,
    destination: ApprovedDestination,
    policy: TransportPolicy,
    bounds: (u64, usize),
    bridge: Arc<GitProcessBridge>,
    state_root: PathBuf,
    reserved: Vec<PathBuf>,
}

impl VerifiedTransportRepositoryGrant {
    /// Bind the admitted repository and configuration to an existing capability.
    pub fn capability_digest(&self, base: &str) -> Result<String, AdapterError> {
        let config = self.config.capability_fingerprint().map_err(|_| denied())?;
        let repository = self
            .repository
            .capability_fingerprint()
            .map_err(|_| denied())?;
        let bound = transport_capability_digest(
            base,
            &self.repository,
            &self.git,
            &self.helper,
            &self.destination,
            &self.policy,
            self.bounds,
        )
        .map_err(|_| denied())?;
        let bytes = serde_json::to_vec(&(
            "noko-transport-grant-v1",
            bound,
            repository,
            config,
            &self.state_root,
            &self.reserved,
            self.bridge.weight,
        ))
        .map_err(|_| denied())?;
        use ring::digest::{SHA256, digest};
        Ok(digest(&SHA256, &bytes)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect())
    }
}

/// Explicitly provisioned repository, destination and helper capabilities.
pub struct GitTransportHost {
    pub repository: PathBuf,
    pub common_dir: PathBuf,
    pub state_root: PathBuf,
    pub reserved: Vec<PathBuf>,
    pub git: TrustedGitExecutable,
    pub helper: TrustedGitExecutable,
    pub destination: ApprovedDestination,
    pub policy: TransportPolicy,
    pub timeout: Duration,
    pub output_limit: usize,
    pub bridge: Arc<GitProcessBridge>,
    pub authority: Arc<dyn GitTransportAuthority>,
}

fn denied() -> AdapterError {
    AdapterError("Git transport unauthorized or unavailable".into())
}

impl GitTransportHost {
    /// Admit the repository before reservation using supervised lock-held discovery.
    pub async fn admit_repository(
        &self,
        cancel: CancellationToken,
    ) -> Result<VerifiedTransportRepositoryGrant, AdapterError> {
        if cancel.is_cancelled()
            || self.timeout.is_zero()
            || self.timeout > Duration::from_secs(300)
            || self.output_limit == 0
            || self.output_limit > 1024 * 1024
        {
            return Err(denied());
        }
        let repo = self.repository.clone();
        let common = self.common_dir.clone();
        let state = self.state_root.clone();
        let reserved = self.reserved.clone();
        let git = self.git.clone();
        let helper = self.helper.clone();
        let destination = self.destination.clone();
        let policy = self.policy.clone();
        let bounds = (self.timeout.as_millis() as u64, self.output_limit);
        let bridge = self.bridge.clone();
        let grant_state = state.clone();
        let grant_reserved = reserved.clone();
        let deadline = tokio::time::Instant::now() + self.timeout;
        let wall =
            chrono::Utc::now() + chrono::Duration::from_std(self.timeout).map_err(|_| denied())?;
        self.bridge
            .execute(deadline, cancel, move |run, retain, cancelled| {
                let layout = RepositoryLayout::admit(&repo, &common).map_err(|_| denied())?;
                let config = ConfigBinding::admit(&layout).map_err(|_| denied())?;
                let root = GitStateRoot::open(&state, &reserved).map_err(|_| denied())?;
                let bootstrap = root
                    .bootstrap(&layout, &config, &reserved, cancelled)
                    .map_err(|_| denied())?;
                retain(Arc::new(bootstrap.custody()));
                let mut runner =
                    |spec| run(spec).map_err(|_| noko_fsafe::FsafeError::IdentityChanged);
                let locked = bootstrap
                    .discover_locked(&git, wall, &mut runner)
                    .map_err(|_| denied())?;
                helper.require_current().map_err(|_| denied())?;
                Ok(VerifiedTransportRepositoryGrant {
                    repository: locked.repository().clone(),
                    config,
                    git,
                    helper,
                    destination,
                    policy,
                    bounds,
                    bridge,
                    state_root: grant_state,
                    reserved: grant_reserved,
                })
            })
            .await?
    }
    /// Authorize before starting discovery and verify all host bindings again under custody.
    pub async fn finalize(
        &self,
        intent: GitTransportIntent,
        cancel: CancellationToken,
    ) -> Result<DurableTransportResult, AdapterError> {
        self.finalize_inner(intent, None, cancel).await
    }

    /// Authenticate a settled Commit receipt and inspect the local snapshot under the
    /// same custody held through transport. The caller must obtain the receipt from
    /// the owner-bound exact predecessor read after staging the transport attempt.
    pub async fn finalize_from_predecessor(
        &self,
        intent: GitTransportIntent,
        predecessor: GitCommitPredecessorReceipt,
        cancel: CancellationToken,
    ) -> Result<DurableTransportResult, AdapterError> {
        self.finalize_inner(intent, Some(predecessor), cancel).await
    }

    async fn finalize_inner(
        &self,
        mut intent: GitTransportIntent,
        predecessor: Option<GitCommitPredecessorReceipt>,
        cancel: CancellationToken,
    ) -> Result<DurableTransportResult, AdapterError> {
        if cancel.is_cancelled()
            || !Arc::ptr_eq(&self.bridge, &intent.grant.bridge)
            || self.state_root != intent.grant.state_root
            || self.reserved != intent.grant.reserved
            || (predecessor.is_none()
                && (!self.authority.authorize(&intent)
                    || intent.snapshot.destination != self.destination))
            || intent.binding.repository != self.repository.to_str().ok_or_else(denied)?
            || self.timeout.is_zero()
            || self.timeout > Duration::from_secs(300)
        {
            return Err(denied());
        }
        let repo = self.repository.clone();
        let common = self.common_dir.clone();
        let state = self.state_root.clone();
        let reserved = self.reserved.clone();
        let git = self.git.clone();
        let helper = self.helper.clone();
        let destination = self.destination.clone();
        let policy = self.policy.clone();
        let timeout = self.timeout;
        let output_limit = self.output_limit;
        let authority = self.authority.clone();
        let deadline = tokio::time::Instant::now() + timeout;
        let wall =
            chrono::Utc::now() + chrono::Duration::from_std(timeout).map_err(|_| denied())?;
        self.bridge
            .execute(deadline, cancel, move |run, retain, cancelled| {
                let operation = || -> Result<DurableTransportResult, AdapterError> {
                    let layout = RepositoryLayout::admit(&repo, &common).map_err(|_| denied())?;
                    let config = ConfigBinding::admit(&layout).map_err(|_| denied())?;
                    let root = GitStateRoot::open(&state, &reserved).map_err(|_| denied())?;
                    let bootstrap = root
                        .bootstrap(&layout, &config, &reserved, cancelled)
                        .map_err(|_| denied())?;
                    retain(Arc::new(bootstrap.custody()));
                    let mut runner =
                        |spec| run(spec).map_err(|_| noko_fsafe::FsafeError::IdentityChanged);
                    let locked = bootstrap
                        .discover_locked(&git, wall, &mut runner)
                        .map_err(|_| denied())?;
                    if *locked.repository() != intent.grant.repository
                        || config != intent.grant.config
                    {
                        return Err(denied());
                    }
                    let digest = intent
                        .grant
                        .capability_digest(&intent.base_capability_digest)?;
                    let live = transport_capability_digest(
                        &intent.base_capability_digest,
                        locked.repository(),
                        &git,
                        &helper,
                        &destination,
                        &policy,
                        (timeout.as_millis() as u64, output_limit),
                    )
                    .map_err(|_| denied())?;
                    let admitted = transport_capability_digest(
                        &intent.base_capability_digest,
                        &intent.grant.repository,
                        &intent.grant.git,
                        &intent.grant.helper,
                        &intent.grant.destination,
                        &intent.grant.policy,
                        intent.grant.bounds,
                    )
                    .map_err(|_| denied())?;
                    if live != admitted {
                        return Err(denied());
                    }
                    if digest != intent.binding.capability_digest {
                        return Err(denied());
                    }
                    if let Some(predecessor) = predecessor {
                        let receipt = predecessor.receipt;
                        // A replayed Commit's journal is bound to its original execution;
                        // without separate lineage proof, do not substitute the settlement.
                        if receipt.route != GitRoute::Commit
                            || receipt.binding_execution_id.as_ref()
                                != Some(&predecessor.settlement_execution_id)
                        {
                            return Err(denied());
                        }
                        let hooks = locked.store().empty_hooks().map_err(|_| denied())?;
                        let invocation = GitInvocation {
                            git: &git,
                            repository: locked.repository(),
                            empty_hooks: &hooks,
                            store: locked.store(),
                            deadline: wall,
                        };
                        let execution = predecessor.settlement_execution_id.to_string();
                        let evidence = CommitEvidence {
                            journal_key: &receipt.journal_key,
                            journal_digest: &receipt.journal_digest,
                            operation_token: &receipt.operation_token,
                            candidate: &receipt.candidate,
                            branch: &receipt.branch,
                            execution_id: &execution,
                            workflow_execution_id: &intent.binding.workflow_execution_id,
                            workflow_id: &intent.binding.workflow_id,
                            step_id: &predecessor.settlement_step_id,
                        };
                        intent.snapshot = inspect_transport_snapshot(
                            &locked,
                            &invocation,
                            &destination,
                            &evidence,
                            &mut runner,
                        )
                        .map_err(|_| denied())?;
                        intent.committed_receipt_digest =
                            crate::git_transport::committed_receipt_digest(
                                &intent.snapshot,
                                &receipt,
                                std::slice::from_ref(&receipt),
                            )?;
                    }
                    if !authority.authorize(&intent) {
                        return Err(denied());
                    }
                    let mut port = ProcessTransport::new(
                        locked.store(),
                        locked.repository(),
                        &git,
                        &helper,
                        destination,
                        (timeout.as_millis() as u64, output_limit),
                        run,
                    )
                    .map_err(|_| denied())?;
                    let isolation = port.isolation().clone();
                    let result = finalize_transport_with_bootstrap(
                        &locked,
                        &mut port,
                        &isolation,
                        &intent.snapshot,
                        &intent.binding,
                        &intent.committed_receipt_digest,
                        &policy,
                    )
                    .map_err(|_| denied());
                    let _ = port.cleanup().map_err(|_| denied())?;
                    result
                };
                operation()
            })
            .await?
    }
}

#[cfg(all(test, unix))]
#[path = "git_transport_host_tests.rs"]
mod tests;
