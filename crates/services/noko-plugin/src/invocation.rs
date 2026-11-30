//! Per-invocation credentials and host-owned manifest context.

mod credential;
mod entry;

use std::{
    collections::BTreeMap,
    fmt,
    sync::{Arc, Mutex},
    time::Instant,
};

use noko_session::SessionId;
use subtle::{Choice, ConditionallySelectable, ConstantTimeEq};
use thiserror::Error;
use uuid::Uuid;

use crate::manifest::PluginId;
use credential::TokenDigest;

pub use credential::{PLUGIN_BEARER_PREFIX, PluginBearerToken};
pub use entry::{EntryKind, InvocationEntry, ManifestEntry, ScopeSet};

const MAX_ACTIVE_INVOCATIONS: usize = 4096;

/// Identifier for one subprocess invocation, independent of its credential.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct InvocationId(Uuid);

impl fmt::Display for InvocationId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(formatter)
    }
}

/// Inputs supplied by the trusted host supervisor.
pub struct InvocationRegistration {
    pub entry: InvocationEntry,
    pub workflow_session_id: Option<SessionId>,
    /// An empty ceiling grants no host scopes.
    pub caller_ceiling: ScopeSet,
    /// True only after the supervisor has established plugin confinement.
    pub confinement_established: bool,
    /// Deadline in the host's monotonic time domain.
    pub expires_at: Instant,
}

/// Host identity and declared policy bound to one invocation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginInvocationContext {
    invocation_id: InvocationId,
    plugin_id: PluginId,
    entry_kind: EntryKind,
    entry_name: String,
    workflow_session_id: Option<SessionId>,
    effective_scopes: ScopeSet,
}

impl PluginInvocationContext {
    pub fn invocation_id(&self) -> InvocationId {
        self.invocation_id
    }

    pub fn plugin_id(&self) -> &PluginId {
        &self.plugin_id
    }

    pub fn entry_kind(&self) -> EntryKind {
        self.entry_kind
    }

    pub fn entry_name(&self) -> &str {
        &self.entry_name
    }

    pub fn workflow_session_id(&self) -> Option<&SessionId> {
        self.workflow_session_id.as_ref()
    }

    pub fn effective_scopes(&self) -> &ScopeSet {
        &self.effective_scopes
    }

    /// Every issued context belongs to an invocation whose confinement was established.
    pub fn confinement_established(&self) -> bool {
        true
    }
}

/// Token issuance or manifest binding error. Messages do not include input values.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Error)]
#[non_exhaustive]
pub enum InvocationError {
    #[error("plugin host scope is invalid")]
    InvalidScope,
    #[error("plugin manifest does not declare the requested entry")]
    EntryNotDeclared,
    #[error("plugin confinement was not established")]
    ConfinementUnavailable,
    #[error("plugin invocation deadline has already expired")]
    Expired,
    #[error("plugin invocation registry is unavailable")]
    Unavailable,
}

struct ActiveInvocation {
    digest: TokenDigest,
    context: PluginInvocationContext,
    expires_at: Instant,
}

/// A process-local registry that retains only token digests and invocation metadata.
#[derive(Clone, Default)]
pub struct PluginInvocationRegistry {
    active: Arc<Mutex<BTreeMap<InvocationId, ActiveInvocation>>>,
}

impl PluginInvocationRegistry {
    /// Create an empty registry. Clones share the same invocation state.
    pub fn new() -> Self {
        Self::default()
    }

    /// Issue a fresh token using the host's supplied monotonic time.
    pub fn issue(
        &self,
        registration: InvocationRegistration,
        now: Instant,
    ) -> Result<InvocationLease, InvocationError> {
        if !registration.confinement_established {
            return Err(InvocationError::ConfinementUnavailable);
        }
        if registration.expires_at <= now {
            return Err(InvocationError::Expired);
        }

        let (invocation_id, token) = credential::mint()?;
        let digest = TokenDigest::new(token.expose_secret());
        let mut active = self
            .active
            .lock()
            .map_err(|_| InvocationError::Unavailable)?;
        active.retain(|_, invocation| now < invocation.expires_at);
        if active.len() >= MAX_ACTIVE_INVOCATIONS
            || active.contains_key(&invocation_id)
            || active
                .values()
                .any(|invocation| bool::from(digest.0.ct_eq(&invocation.digest.0)))
        {
            return Err(InvocationError::Unavailable);
        }

        let entry = registration.entry;
        active.insert(
            invocation_id,
            ActiveInvocation {
                digest,
                context: PluginInvocationContext {
                    invocation_id,
                    plugin_id: entry.plugin_id,
                    entry_kind: entry.kind,
                    entry_name: entry.name,
                    workflow_session_id: registration.workflow_session_id,
                    effective_scopes: entry
                        .declared_scopes
                        .intersection(&registration.caller_ceiling),
                },
                expires_at: registration.expires_at,
            },
        );
        Ok(InvocationLease {
            registry: self.clone(),
            invocation_id,
            token,
        })
    }

    /// Remove an invocation after exit or timeout, including while a lease is still held.
    pub fn revoke(&self, invocation_id: InvocationId) -> bool {
        self.active
            .lock()
            .ok()
            .and_then(|mut active| active.remove(&invocation_id))
            .is_some()
    }

    pub(super) fn authenticate(&self, bearer: &str, now: Instant) -> Option<InvocationId> {
        let digest = TokenDigest::from_bearer(bearer)?;
        let mut active = self.active.lock().ok()?;
        active.retain(|_, invocation| now < invocation.expires_at);

        let mut found = Choice::from(0);
        let mut selected = [0; 16];
        for (id, invocation) in active.iter() {
            // Compare every fixed-size digest and select the identity without
            // branching on a match or exiting the scan early.
            let equal = digest.0.ct_eq(&invocation.digest.0);
            for (slot, byte) in selected.iter_mut().zip(id.0.as_bytes()) {
                *slot = u8::conditional_select(slot, byte, equal);
            }
            found |= equal;
        }
        bool::from(found).then(|| InvocationId(Uuid::from_bytes(selected)))
    }

    pub(super) fn with_active<T>(
        &self,
        invocation_id: InvocationId,
        now: Instant,
        use_context: impl FnOnce(&PluginInvocationContext) -> T,
    ) -> Option<T> {
        let mut active = self.active.lock().ok()?;
        active.retain(|_, invocation| now < invocation.expires_at);
        active
            .get(&invocation_id)
            .map(|invocation| use_context(&invocation.context))
    }
}

/// A scoped host credential. Dropping the lease revokes access and zeroizes its token.
#[must_use]
pub struct InvocationLease {
    registry: PluginInvocationRegistry,
    invocation_id: InvocationId,
    token: PluginBearerToken,
}

impl InvocationLease {
    pub fn invocation_id(&self) -> InvocationId {
        self.invocation_id
    }

    /// Secret to inject only into the bound subprocess.
    pub fn token(&self) -> &PluginBearerToken {
        &self.token
    }

    /// Revoke immediately and release the zeroizing token.
    pub fn revoke(self) {
        drop(self);
    }
}

impl fmt::Debug for InvocationLease {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("InvocationLease")
            .field("invocation_id", &self.invocation_id)
            .field("token", &self.token)
            .finish_non_exhaustive()
    }
}

impl Drop for InvocationLease {
    fn drop(&mut self) {
        self.registry.revoke(self.invocation_id);
    }
}
