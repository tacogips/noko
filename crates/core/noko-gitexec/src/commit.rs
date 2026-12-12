//! Journaled commit transaction orchestration. The host must supply a custody-backed backend.
use crate::{FinalizationStore, StoreError};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

const MAX_INDEX: u64 = 64 * 1024 * 1024;
const MAX_RECORD: u64 = 128 * 1024;

/// Exact host-authorized execution and capability binding.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CommitBinding {
    pub repository: String,
    pub workflow_id: String,
    pub step_id: String,
    pub route: String,
    pub chain_id: String,
    pub workflow_execution_id: String,
    pub step_execution_id: String,
    pub attempt: u32,
    /// A host-generated digest of the complete effective commit capability.
    pub capability_digest: String,
}

/// Rendered and validated commit input.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CommitInput {
    pub files: Vec<String>,
    pub message: String,
}

/// Immutable record of a prepared commit transaction.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CommitJournal {
    pub schema_version: u32,
    pub binding: CommitBinding,
    pub input: CommitInput,
    pub input_digest: String,
    pub original_index_digest: String,
    pub prepared_index_digest: String,
    pub tree: String,
    pub parent: String,
    pub candidate: String,
    pub branch: String,
    pub operation_token: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Link {
    step_execution_id: String,
    attempt: u32,
    journal_key: String,
    journal_digest: String,
}

/// Index compatibility with the prepared commit, observed through Git.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IndexState {
    AtCandidate,
    Compatible,
    Conflict,
}

/// Repository observations used for safe reconciliation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Observed {
    pub head: String,
    pub branch: String,
    pub head_branch: String,
    pub seen: bool,
    pub index: IndexState,
}

/// Points at which a host can inject failures for recovery testing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FinalizationPhase {
    CanonicalRead,
    PreparedIndex,
    Journal,
    IndexLock,
    RefUpdate,
    IndexPublication,
    OutputPublication,
}

/// Prepared objects and the bounded private index produced by the backend.
/// Implementations must admit and revalidate the repository, validate paths and filters,
/// preserve unrelated index entries, enforce identity privacy, and use confined Git custody.
pub trait CommitBackend {
    /// Validate backend-specific replay authority before reading any journal.
    fn check_binding(&self, _binding: &CommitBinding) -> Result<(), CommitError> {
        Ok(())
    }
    /// Verify that the backend uses the same store whose lock is held.
    fn check_store(&self, _store: &FinalizationStore) -> Result<(), CommitError> {
        Ok(())
    }
    fn prepare(
        &mut self,
        binding: &CommitBinding,
        input: &CommitInput,
        token: &str,
    ) -> Result<(CommitJournal, Vec<u8>), CommitError>;
    /// Verify the prepared index tree and candidate commit contents, parent and identity.
    fn verify(&mut self, journal: &CommitJournal, index: &[u8]) -> Result<(), CommitError>;
    /// Observe ref, symbolic HEAD, reflog and index compatibility.
    fn observe(&mut self, journal: &CommitJournal) -> Result<Observed, CommitError>;
    /// Run the Git-managed exact-old ref transaction.
    fn advance(&mut self, journal: &CommitJournal) -> Result<(), CommitError>;
    /// Ask Git to fast-forward the canonical index and verify the result.
    fn sync_index(&mut self, journal: &CommitJournal) -> Result<(), CommitError>;
    fn phase(&mut self, _phase: FinalizationPhase) -> Result<(), CommitError> {
        Ok(())
    }
}

/// Returned separately from the payload; token is intended for the runtime side channel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommitResult {
    pub already_committed: bool,
    pub index_synchronized: bool,
    /// Private journal identifiers for the runner-owned receipt channel.
    pub journal_key: String,
    pub journal_digest: String,
    pub journal: CommitJournal,
    pub finalization_token: String,
}

#[derive(Debug, thiserror::Error)]
pub enum CommitError {
    #[error(transparent)]
    Store(#[from] StoreError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("invalid commit input or binding")]
    InvalidInput,
    #[error("journal or replay binding mismatch")]
    Binding,
    #[error("ambiguous repository state")]
    Ambiguous,
    #[error("branch moved before publication")]
    BranchMoved,
    #[error("backend failed: {0}")]
    Backend(String),
}

pub(crate) fn digest(bytes: &[u8]) -> String {
    let hash = ring::digest::digest(&ring::digest::SHA256, bytes);
    hash.as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}
fn encoded<T: Serialize>(value: &T) -> Result<Vec<u8>, CommitError> {
    Ok(serde_json::to_vec(value)?)
}
fn hash_id(value: &str) -> String {
    digest(value.as_bytes())
}
fn valid_hex(s: &str, sizes: &[usize]) -> bool {
    sizes.contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
pub(crate) fn validate(
    binding: &CommitBinding,
    input: &CommitInput,
    predecessors: &[String],
) -> Result<(), CommitError> {
    if binding.repository.is_empty()
        || binding.workflow_id.is_empty()
        || binding.step_id.is_empty()
        || binding.route != "commit"
        || !valid_hex(&binding.chain_id, &[64])
        || binding.workflow_execution_id.is_empty()
        || binding.step_execution_id.is_empty()
        || binding.attempt == 0
        || !valid_hex(&binding.capability_digest, &[64])
        || input.files.is_empty()
        || input.files.len() > 2048
        || input.message.trim() != input.message
        || input.message.is_empty()
        || input.message.len() > 4096
        || input.message.contains('\0')
        || predecessors.len() >= binding.attempt as usize
    {
        return Err(CommitError::InvalidInput);
    }
    let mut seen = HashSet::new();
    if predecessors
        .iter()
        .any(|p| p.is_empty() || p == &binding.step_execution_id || !seen.insert(p))
    {
        return Err(CommitError::InvalidInput);
    }
    seen.clear();
    for path in &input.files {
        if path.starts_with(['/', ':'])
            || path.contains(['\0', '\r', '\n'])
            || path
                .split('/')
                .any(|p| p.is_empty() || p == "." || p == "..")
            || path.split('/').next() == Some(".git")
            || !seen.insert(path)
        {
            return Err(CommitError::InvalidInput);
        }
    }
    Ok(())
}
pub(crate) fn input_digest(input: &CommitInput) -> Result<String, CommitError> {
    let mut value = serde_json::json!({"files": input.files, "message": input.message, "operation": "noko/git-commit"});
    value.sort_all_objects();
    Ok(digest(&encoded(&value)?))
}
pub(crate) fn key(binding: &CommitBinding, input_digest: &str) -> Result<String, CommitError> {
    let mut value = serde_json::json!({"repository": binding.repository, "workflowExecutionId": binding.workflow_execution_id, "stepExecutionId": binding.step_execution_id, "attempt": binding.attempt, "renderedInputDigest": input_digest});
    value.sort_all_objects();
    Ok(digest(&encoded(&value)?))
}
fn validate_journal(
    j: &CommitJournal,
    binding: &CommitBinding,
    input: &CommitInput,
    replay: bool,
) -> Result<(), CommitError> {
    if j.schema_version != 2
        || j.binding.repository != binding.repository
        || j.binding.workflow_id != binding.workflow_id
        || j.binding.step_id != binding.step_id
        || j.binding.route != binding.route
        || j.binding.chain_id != binding.chain_id
        || j.binding.workflow_execution_id != binding.workflow_execution_id
        || j.binding.capability_digest != binding.capability_digest
        || (!replay && j.binding != *binding)
        || (replay
            && (j.binding.attempt >= binding.attempt
                || j.binding.step_execution_id == binding.step_execution_id))
        || j.input != *input
        || j.input_digest != input_digest(input)?
        || !valid_hex(&j.original_index_digest, &[64])
        || !valid_hex(&j.prepared_index_digest, &[64])
        || !valid_hex(&j.tree, &[40, 64])
        || !valid_hex(&j.parent, &[40, 64])
        || !valid_hex(&j.candidate, &[40, 64])
        || j.parent.len() != j.candidate.len()
        || j.tree.len() != j.parent.len()
        || !j.branch.starts_with("refs/heads/")
        || j.branch.len() <= 11
        || !valid_hex(&j.operation_token, &[32])
    {
        return Err(CommitError::Binding);
    }
    Ok(())
}
fn missing(error: &StoreError) -> bool {
    matches!(error, StoreError::Filesystem(noko_fsafe::FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound)
}

/// Prepare or replay one transaction. The store lock spans all record and backend operations.
/// The host must use exactly one store for each repository common directory and
/// retain exclusive ownership of the repository. Other writers must follow Git's
/// lock protocol and must not convert branches to symbolic refs. Noko never
/// manipulates Git lock files; Git owns the ref and index lock lifetimes.
pub fn finalize_commit(
    store: &FinalizationStore,
    backend: &mut impl CommitBackend,
    binding: &CommitBinding,
    input: &CommitInput,
    predecessors: &[String],
) -> Result<CommitResult, CommitError> {
    validate(binding, input, predecessors)?;
    finalize_commit_inner(
        store,
        backend,
        binding,
        input,
        predecessors,
        std::sync::Arc::new(store.lock()?),
        |_| {},
    )
}

/// Finalize while making the held store lock available to a process custodian.
/// The custodian must retain the supplied handle whenever a child is not proven stopped.
pub fn finalize_commit_with_custody(
    store: &FinalizationStore,
    backend: &mut impl CommitBackend,
    binding: &CommitBinding,
    input: &CommitInput,
    predecessors: &[String],
    cancelled: impl FnMut() -> bool,
    retain: impl FnMut(std::sync::Arc<dyn Send + Sync>),
) -> Result<CommitResult, CommitError> {
    validate(binding, input, predecessors)?;
    let lock = store.lock_cancellable(cancelled)?;
    finalize_commit_inner(
        store,
        backend,
        binding,
        input,
        predecessors,
        std::sync::Arc::new(lock),
        retain,
    )
}

/// Finalize using the exact lock retained during trusted bootstrap discovery.
/// The supervisor must retain custody whenever a child is not proven stopped.
pub fn finalize_commit_with_bootstrap(
    bootstrap: &crate::BootstrapFinalization,
    backend: &mut impl CommitBackend,
    binding: &CommitBinding,
    input: &CommitInput,
    predecessors: &[String],
    retain: impl FnMut(std::sync::Arc<dyn Send + Sync>),
) -> Result<CommitResult, CommitError> {
    bootstrap.store.require_repository(&bootstrap.repository)?;
    finalize_commit_inner(
        &bootstrap.store,
        backend,
        binding,
        input,
        predecessors,
        bootstrap.custody.lock.clone(),
        retain,
    )
}

fn finalize_commit_inner(
    store: &FinalizationStore,
    backend: &mut impl CommitBackend,
    binding: &CommitBinding,
    input: &CommitInput,
    predecessors: &[String],
    lock: std::sync::Arc<noko_flock::LockFile>,
    mut retain: impl FnMut(std::sync::Arc<dyn Send + Sync>),
) -> Result<CommitResult, CommitError> {
    validate(binding, input, predecessors)?;
    retain(lock.clone());
    let _lock = lock;
    backend.check_binding(binding)?;
    backend.check_store(store)?;
    let mut found = None;
    for (offset, predecessor) in predecessors.iter().enumerate() {
        let bytes = match store.read(&format!("links/{}.json", hash_id(predecessor)), MAX_RECORD) {
            Ok(bytes) => bytes,
            Err(e) if missing(&e) => {
                // A crash can leave the durable journal without its lookup link.
                // Its key is deterministic for the predecessor and rendered input.
                let mut previous = binding.clone();
                previous.step_execution_id = predecessor.clone();
                previous.attempt = binding.attempt - 1 - offset as u32;
                let journal_key = key(&previous, &input_digest(input)?)?;
                let data = match store.read(&format!("journals/{journal_key}.json"), MAX_RECORD) {
                    Ok(data) => data,
                    Err(e) if missing(&e) => continue,
                    Err(e) => return Err(e.into()),
                };
                let journal: CommitJournal = serde_json::from_slice(&data)?;
                validate_journal(&journal, binding, input, true)?;
                if journal.binding != previous
                    || key(&journal.binding, &journal.input_digest)? != journal_key
                {
                    return Err(CommitError::Binding);
                }
                found = Some((journal, journal_key, data));
                break;
            }
            Err(e) => return Err(e.into()),
        };
        let link: Link = serde_json::from_slice(&bytes)?;
        if link.step_execution_id != *predecessor
            || link.attempt != binding.attempt - 1 - offset as u32
            || !valid_hex(&link.journal_key, &[64])
        {
            return Err(CommitError::Binding);
        }
        let data = store.read(&format!("journals/{}.json", link.journal_key), MAX_RECORD)?;
        if digest(&data) != link.journal_digest {
            return Err(CommitError::Binding);
        }
        let journal: CommitJournal = serde_json::from_slice(&data)?;
        validate_journal(&journal, binding, input, true)?;
        if journal.binding.attempt > link.attempt
            || key(&journal.binding, &journal.input_digest)? != link.journal_key
        {
            return Err(CommitError::Binding);
        }
        found = Some((journal, link.journal_key, data));
        break;
    }
    // Check an existing current link even when a predecessor resolved: a
    // conflicting alias must fail before any repository publication.
    match store.read(
        &format!("links/{}.json", hash_id(&binding.step_execution_id)),
        MAX_RECORD,
    ) {
        Ok(bytes) => {
            let link: Link = serde_json::from_slice(&bytes)?;
            if link.step_execution_id != binding.step_execution_id
                || link.attempt != binding.attempt
                || !valid_hex(&link.journal_key, &[64])
            {
                return Err(CommitError::Binding);
            }
            let data = store.read(&format!("journals/{}.json", link.journal_key), MAX_RECORD)?;
            if digest(&data) != link.journal_digest {
                return Err(CommitError::Binding);
            }
            let journal: CommitJournal = serde_json::from_slice(&data)?;
            validate_journal(&journal, binding, input, journal.binding != *binding)?;
            if key(&journal.binding, &journal.input_digest)? != link.journal_key
                || found
                    .as_ref()
                    .is_some_and(|(_, key, bytes)| *key != link.journal_key || *bytes != data)
            {
                return Err(CommitError::Binding);
            }
            found = Some((journal, link.journal_key, data));
        }
        Err(e) if missing(&e) => {}
        Err(e) => return Err(e.into()),
    }
    // Re-entering the same execution before its link was published also
    // reuses its durable journal.
    if found.is_none() {
        let journal_key = key(binding, &input_digest(input)?)?;
        match store.read(&format!("journals/{journal_key}.json"), MAX_RECORD) {
            Ok(data) => {
                let journal: CommitJournal = serde_json::from_slice(&data)?;
                validate_journal(&journal, binding, input, false)?;
                found = Some((journal, journal_key, data));
            }
            Err(e) if missing(&e) => {}
            Err(e) => return Err(e.into()),
        }
    }
    let replay = found.is_some();
    let (journal, journal_key, data) = if let Some(found) = found {
        found
    } else {
        let token = uuid::Uuid::new_v4().simple().to_string();
        backend.phase(FinalizationPhase::CanonicalRead)?;
        let (journal, index) = backend.prepare(binding, input, &token)?;
        validate_journal(&journal, binding, input, false)?;
        if journal.operation_token != token
            || index.len() as u64 > MAX_INDEX
            || digest(&index) != journal.prepared_index_digest
        {
            return Err(CommitError::Binding);
        }
        backend.verify(&journal, &index)?;
        let journal_key = key(binding, &journal.input_digest)?;
        store.create(&format!("prepared/{journal_key}.index"), &index)?;
        backend.phase(FinalizationPhase::PreparedIndex)?;
        let data = encoded(&journal)?;
        if data.len() as u64 > MAX_RECORD {
            return Err(CommitError::InvalidInput);
        }
        store.create(&format!("journals/{journal_key}.json"), &data)?;
        backend.phase(FinalizationPhase::Journal)?;
        let link = Link {
            step_execution_id: binding.step_execution_id.clone(),
            attempt: binding.attempt,
            journal_key: journal_key.clone(),
            journal_digest: digest(&data),
        };
        store.create(
            &format!("links/{}.json", hash_id(&binding.step_execution_id)),
            &encoded(&link)?,
        )?;
        (journal, journal_key, data)
    };
    let index = store.read(&format!("prepared/{journal_key}.index"), MAX_INDEX)?;
    if digest(&index) != journal.prepared_index_digest {
        return Err(CommitError::Binding);
    }
    backend.verify(&journal, &index)?;
    // Publish a replay alias before dispatch, including when recovering an
    // earlier journal whose original link was never written.
    let link = Link {
        step_execution_id: binding.step_execution_id.clone(),
        attempt: binding.attempt,
        journal_key: journal_key.clone(),
        journal_digest: digest(&data),
    };
    store.create(
        &format!("links/{}.json", hash_id(&binding.step_execution_id)),
        &encoded(&link)?,
    )?;
    match store.read(&format!("terminal/{journal_key}"), 12) {
        Ok(bytes) if bytes == b"branch-moved" => return Err(CommitError::BranchMoved),
        Ok(_) => return Err(CommitError::Binding),
        Err(error) if missing(&error) => {}
        Err(error) => return Err(error.into()),
    }
    match store.read(&format!("dispatched/{journal_key}"), 10) {
        Ok(bytes) if bytes == b"dispatched" => {}
        Ok(_) => return Err(CommitError::Binding),
        Err(error) if missing(&error) => {}
        Err(error) => return Err(error.into()),
    }
    backend.phase(FinalizationPhase::IndexLock)?;
    let mut state = backend.observe(&journal)?;
    if state.branch != journal.branch || state.head_branch != journal.branch {
        return Err(CommitError::Ambiguous);
    }
    if !state.seen {
        if state.head == journal.candidate {
            return Err(CommitError::Ambiguous);
        }
        if state.head != journal.parent {
            store.create(&format!("terminal/{journal_key}"), b"branch-moved")?;
            return Err(CommitError::BranchMoved);
        }
        if state.index == IndexState::Conflict {
            return Err(CommitError::Ambiguous);
        }
        // This durable marker precedes every dispatch, including a safe retry
        // of the same exact-old transaction following an uncertain outcome.
        store.create(&format!("dispatched/{journal_key}"), b"dispatched")?;
        backend.phase(FinalizationPhase::RefUpdate)?;
        backend
            .advance(&journal)
            .map_err(|_| CommitError::Ambiguous)?;
        state = backend.observe(&journal)?;
    }
    if !state.seen
        || state.head != journal.candidate
        || state.branch != journal.branch
        || state.head_branch != journal.branch
    {
        return Err(CommitError::Ambiguous);
    }
    let index_synchronized = match state.index {
        IndexState::AtCandidate => true,
        IndexState::Compatible => {
            backend.sync_index(&journal)?;
            true
        }
        IndexState::Conflict => false,
    };
    backend.phase(FinalizationPhase::IndexPublication)?;
    let link = Link {
        step_execution_id: binding.step_execution_id.clone(),
        attempt: binding.attempt,
        journal_key: journal_key.clone(),
        journal_digest: digest(&data),
    };
    store.create(
        &format!("links/{}.json", hash_id(&binding.step_execution_id)),
        &encoded(&link)?,
    )?;
    backend.phase(FinalizationPhase::OutputPublication)?;
    Ok(CommitResult {
        already_committed: replay,
        index_synchronized,
        journal_key: journal_key.clone(),
        journal_digest: digest(&data),
        finalization_token: format!(
            "git-finalization-v1:{journal_key}:{}",
            journal.operation_token
        ),
        journal,
    })
}

#[cfg(test)]
mod canonical_digest_tests {
    use super::*;

    #[test]
    fn input_digest_matches_feature_off_digest() {
        let input = CommitInput {
            files: vec!["z.txt".into(), "a.txt".into()],
            message: "record change".into(),
        };
        assert_eq!(
            input_digest(&input).unwrap(),
            "ccca9554badaba17847a43cc25b66e0ae56cbd47438c143e00ce5913dcfdc6d5"
        );
    }

    #[test]
    fn journal_key_matches_feature_off_digest() {
        let binding = CommitBinding {
            repository: "repo".into(),
            workflow_id: "flow".into(),
            step_id: "step".into(),
            route: "route".into(),
            chain_id: "chain".into(),
            workflow_execution_id: "session".into(),
            step_execution_id: "execution".into(),
            attempt: 1,
            capability_digest: "capability".into(),
        };
        assert_eq!(
            key(&binding, "abc").unwrap(),
            "101ca0deca3621e51c8133c9717a36b649549e99cdf7b53287a647ac5c92357e"
        );
    }
}
