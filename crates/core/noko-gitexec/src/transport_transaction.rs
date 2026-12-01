//! Locked, durable transport transaction over a host-confined remote port.
use crate::transport::{admit, hash, wildcard};
use crate::{
    FinalizationStore, Isolation, ReplayDisposition, StoreError, TransportBinding,
    TransportDisposition, TransportError, TransportJournal, TransportPort, TransportReceipt,
    TransportResult, TransportSnapshot,
};
use std::collections::HashSet;

const MAX_RECORD: u64 = 128 * 1024;

/// Effective host grant. Its digest in the binding must cover all of these values.
#[derive(Clone, serde::Serialize)]
pub struct TransportPolicy {
    pub allowed_remotes: Vec<String>,
    pub allowed_branches: Vec<String>,
    pub allow_local: bool,
    pub allow_create: bool,
}

/// A receipt exists only when an actual durable dispatch was observed.
#[derive(Debug)]
pub struct DurableTransportResult {
    pub result: TransportResult,
    pub receipt: Option<TransportReceipt>,
    pub replayed_from: Option<String>,
}

#[derive(Debug, thiserror::Error)]
pub enum DurableTransportError {
    #[error(transparent)]
    Store(#[from] StoreError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Transport(#[from] TransportError),
    #[error("invalid or conflicting transport authority")]
    Binding,
    #[error("remote effect is uncertain")]
    Ambiguous,
}

// TransportError intentionally has no public error display in the stateless API.
impl std::fmt::Display for TransportError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "transport error: {self:?}")
    }
}
impl std::error::Error for TransportError {}

fn missing(error: &StoreError) -> bool {
    matches!(error, StoreError::Filesystem(noko_fsafe::FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound)
}
fn key(id: &str) -> String {
    crate::commit::digest(id.as_bytes())
}
fn read(store: &FinalizationStore, path: &str) -> Result<Option<Vec<u8>>, DurableTransportError> {
    match store.read(path, MAX_RECORD) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if missing(&e) => Ok(None),
        Err(e) => Err(e.into()),
    }
}
fn validate(binding: &TransportBinding, receipt: &str) -> Result<(), DurableTransportError> {
    let mut seen = HashSet::new();
    if binding.repository.is_empty()
        || binding.workflow_execution_id.is_empty()
        || binding.workflow_id.is_empty()
        || binding.step_id.is_empty()
        || !matches!(binding.route.as_str(), "push" | "publish")
        || binding.chain_id.is_empty()
        || binding.step_execution_id.is_empty()
        || binding.attempt == 0
        || binding.capability_digest.is_empty()
        || receipt.is_empty()
        || binding.predecessors.len() >= binding.attempt as usize
        || binding
            .predecessors
            .iter()
            .any(|p| p.is_empty() || p == &binding.step_execution_id || !seen.insert(p))
    {
        return Err(DurableTransportError::Binding);
    }
    Ok(())
}
fn output(
    s: &TransportSnapshot,
    disposition: TransportDisposition,
    created: bool,
) -> TransportResult {
    TransportResult {
        disposition,
        created,
        remote: s.destination.remote.clone(),
        branch: s.destination.branch.clone(),
        head: s.head.clone(),
    }
}

/// Hold the store lock across admission, observation, durable dispatch and verification.
/// The host owns the repository, validates the committed receipt and supplies trusted lineage;
/// the port must enforce bounded isolation and an exact old-value lease, including absence.
pub fn finalize_transport(
    store: &FinalizationStore,
    port: &mut impl TransportPort,
    isolation: &Isolation,
    snapshot: &TransportSnapshot,
    binding: &TransportBinding,
    committed_receipt_digest: &str,
    policy: &TransportPolicy,
) -> Result<DurableTransportResult, DurableTransportError> {
    validate(binding, committed_receipt_digest)?;
    let _lock = store.lock()?;
    finalize_locked(
        store,
        port,
        isolation,
        snapshot,
        binding,
        committed_receipt_digest,
        policy,
    )
}

/// Finalize under the exact lock acquired before supervised repository discovery.
pub fn finalize_transport_with_bootstrap(
    bootstrap: &crate::BootstrapFinalization,
    port: &mut impl TransportPort,
    isolation: &Isolation,
    snapshot: &TransportSnapshot,
    binding: &TransportBinding,
    committed_receipt_digest: &str,
    policy: &TransportPolicy,
) -> Result<DurableTransportResult, DurableTransportError> {
    validate(binding, committed_receipt_digest)?;
    bootstrap.store.require_repository(&bootstrap.repository)?;
    finalize_locked(
        &bootstrap.store,
        port,
        isolation,
        snapshot,
        binding,
        committed_receipt_digest,
        policy,
    )
}

fn finalize_locked(
    store: &FinalizationStore,
    port: &mut impl TransportPort,
    isolation: &Isolation,
    snapshot: &TransportSnapshot,
    binding: &TransportBinding,
    committed_receipt_digest: &str,
    policy: &TransportPolicy,
) -> Result<DurableTransportResult, DurableTransportError> {
    admit(
        snapshot,
        isolation,
        &policy.allowed_remotes,
        policy.allow_local,
    )?;
    if !port.approve(&snapshot.destination) {
        return Err(TransportError::Admission.into());
    }
    if snapshot.behind != 0 {
        return Err(TransportError::Diverged.into());
    }
    if binding.route == "publish" {
        let short = snapshot
            .destination
            .branch
            .strip_prefix("refs/heads/")
            .ok_or(TransportError::Admission)?;
        if !policy.allowed_branches.iter().any(|p| wildcard(p, short))
            || (snapshot.tracking_ref.is_empty()
                && (!policy.allow_create || !policy.allowed_branches.iter().any(|p| p == short)))
        {
            return Err(TransportError::Admission.into());
        }
    }
    let mut found = None;
    for (offset, id) in std::iter::once(&binding.step_execution_id)
        .chain(binding.predecessors.iter())
        .enumerate()
    {
        let journal_key = key(id);
        if let Some(bytes) = read(store, &format!("transport/{journal_key}.json"))? {
            let journal: TransportJournal = serde_json::from_slice(&bytes)?;
            if journal.binding.step_execution_id != *id
                || journal.binding.attempt != binding.attempt - offset as u32
            {
                return Err(DurableTransportError::Binding);
            }
            if found.is_some() {
                return Err(DurableTransportError::Binding);
            }
            found = Some((journal_key, journal));
        }
    }
    let destination_digest =
        crate::commit::digest(&serde_json::to_vec(&(&snapshot.destination.url, policy))?);
    // A refusal is provable only for the first attempt, while the lock confirms
    // that neither a journal nor a dispatch marker exists for this binding.
    // Persist the exact evidence before reporting it and fence later dispatches.
    let proof_path = format!("transport/{}.refused", key(&binding.step_execution_id));
    let proof = serde_json::to_vec(&(
        "untracked-push-v1",
        binding,
        &destination_digest,
        committed_receipt_digest,
        &snapshot.destination.remote,
        &snapshot.destination.branch,
        &snapshot.head,
        &snapshot.expected_head,
        &snapshot.tracking_ref,
    ))?;
    let existing_proof = read(store, &proof_path)?;
    if existing_proof.is_some() || (binding.route == "push" && snapshot.tracking_ref.is_empty()) {
        if binding.attempt != 1
            || !binding.predecessors.is_empty()
            || found.is_some()
            || read(
                store,
                &format!("transport/{}.dispatch", key(&binding.step_execution_id)),
            )?
            .is_some()
        {
            return Err(DurableTransportError::Ambiguous);
        }
        if let Some(existing) = existing_proof {
            if existing != proof || binding.route != "push" || !snapshot.tracking_ref.is_empty() {
                return Err(DurableTransportError::Binding);
            }
        } else {
            store.create(&proof_path, &proof)?;
        }
        return Ok(DurableTransportResult {
            result: output(snapshot, TransportDisposition::ProvenRefusal, false),
            receipt: None,
            replayed_from: None,
        });
    }
    // Reject changed authority before performing a remote query.
    if let Some((journal_key, journal)) = &found {
        let expected = TransportJournal {
            schema_version: 2,
            binding: binding.clone(),
            destination_digest: destination_digest.clone(),
            committed_receipt_digest: committed_receipt_digest.to_owned(),
            remote: snapshot.destination.remote.clone(),
            remote_ref: snapshot.destination.branch.clone(),
            candidate: snapshot.head.clone(),
            expected_old: journal.expected_old.clone(),
            operation_token: journal.operation_token.clone(),
        };
        if journal.replay(journal_key, &expected, journal.expected_old.as_deref())
            == ReplayDisposition::BindingRejected
        {
            return Err(DurableTransportError::Binding);
        }
    }
    let tip = port
        .remote_tip(isolation, &snapshot.destination)
        .map_err(|error| {
            if found.is_some() {
                DurableTransportError::Ambiguous
            } else {
                error.into()
            }
        })?;
    let (journal_key, journal, replay) = if let Some((journal_key, journal)) = found {
        let expected = TransportJournal {
            schema_version: 2,
            binding: binding.clone(),
            destination_digest,
            committed_receipt_digest: committed_receipt_digest.to_owned(),
            remote: snapshot.destination.remote.clone(),
            remote_ref: snapshot.destination.branch.clone(),
            candidate: snapshot.head.clone(),
            expected_old: journal.expected_old.clone(),
            operation_token: journal.operation_token.clone(),
        };
        let disposition = journal.replay(&journal_key, &expected, tip.as_deref());
        match disposition {
            ReplayDisposition::BindingRejected => return Err(DurableTransportError::Binding),
            ReplayDisposition::Ambiguous => return Err(DurableTransportError::Ambiguous),
            ReplayDisposition::Replayed { receipt, from } => {
                if read(store, &format!("transport/{journal_key}.dispatch"))?.as_deref()
                    != Some(b"dispatched")
                {
                    return Err(DurableTransportError::Ambiguous);
                }
                return Ok(DurableTransportResult {
                    result: output(
                        snapshot,
                        TransportDisposition::Applied,
                        journal.expected_old.is_none(),
                    ),
                    receipt: Some(receipt),
                    replayed_from: Some(from),
                });
            }
            ReplayDisposition::RetryWithLease { .. } => {}
        }
        (journal_key, journal, true)
    } else {
        if tip.as_deref() == Some(snapshot.head.as_str()) {
            return Ok(DurableTransportResult {
                result: output(snapshot, TransportDisposition::AlreadyCurrent, false),
                receipt: None,
                replayed_from: None,
            });
        }
        match &tip {
            Some(_) if snapshot.tracking_ref.is_empty() => {
                return Err(TransportError::Diverged.into());
            }
            Some(old) if !hash(old) => return Err(TransportError::Diverged.into()),
            Some(old)
                if binding.route == "push"
                    && (snapshot.parents.len() != 1 || snapshot.parents[0] != *old) =>
            {
                return Err(TransportError::Diverged.into());
            }
            Some(old)
                if binding.route == "publish"
                    && !port.is_ancestor(
                        isolation,
                        &snapshot.destination,
                        old,
                        &snapshot.head,
                    )? =>
            {
                return Err(TransportError::Diverged.into());
            }
            None if binding.route == "push"
                || !policy.allow_create
                || !policy.allowed_branches.iter().any(|p| {
                    Some(p.as_str()) == snapshot.destination.branch.strip_prefix("refs/heads/")
                }) =>
            {
                return Err(TransportError::MissingBranch.into());
            }
            _ => {}
        }
        let journal = TransportJournal {
            schema_version: 2,
            binding: binding.clone(),
            destination_digest,
            committed_receipt_digest: committed_receipt_digest.to_owned(),
            remote: snapshot.destination.remote.clone(),
            remote_ref: snapshot.destination.branch.clone(),
            candidate: snapshot.head.clone(),
            expected_old: tip,
            operation_token: uuid::Uuid::new_v4().simple().to_string(),
        };
        let journal_key = key(&binding.step_execution_id);
        let bytes = serde_json::to_vec(&journal)?;
        if bytes.len() as u64 > MAX_RECORD {
            return Err(DurableTransportError::Binding);
        }
        store.create(&format!("transport/{journal_key}.json"), &bytes)?;
        (journal_key, journal, false)
    };
    store.create(&format!("transport/{journal_key}.dispatch"), b"dispatched")?;
    port.push(
        isolation,
        &snapshot.destination,
        &journal.candidate,
        journal.expected_old.as_deref(),
    )
    .map_err(|_| DurableTransportError::Ambiguous)?;
    if port
        .remote_tip(isolation, &snapshot.destination)
        .map_err(|_| DurableTransportError::Ambiguous)?
        .as_deref()
        != Some(journal.candidate.as_str())
    {
        return Err(DurableTransportError::Ambiguous);
    }
    Ok(DurableTransportResult {
        result: output(
            snapshot,
            TransportDisposition::Applied,
            journal.expected_old.is_none(),
        ),
        receipt: Some(journal.receipt(&journal_key)?),
        replayed_from: replay.then_some(journal.binding.step_execution_id),
    })
}
