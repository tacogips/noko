//! Durable-ready transport receipts. Persistence and lineage authority belong to the host.
use serde::{Deserialize, Serialize};

/// Host-provided v2 authority; predecessors must come from the trusted attempt table.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TransportBinding {
    pub repository: String,
    pub workflow_execution_id: String,
    pub workflow_id: String,
    pub step_id: String,
    pub route: String,
    pub chain_id: String,
    pub step_execution_id: String,
    pub attempt: u32,
    pub capability_digest: String,
    pub predecessors: Vec<String>,
}

/// Persist atomically before a remote mutation under the host's exclusive custody lock.
/// `destination_digest` binds the exact URL without exposing it in the receipt.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TransportJournal {
    pub schema_version: u32,
    pub binding: TransportBinding,
    pub destination_digest: String,
    pub committed_receipt_digest: String,
    pub remote: String,
    pub remote_ref: String,
    pub candidate: String,
    pub expected_old: Option<String>,
    pub operation_token: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TransportReceipt {
    pub journal_key: String,
    pub journal_digest: String,
    pub operation_token: String,
    pub candidate: String,
    pub remote_ref: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReplayDisposition {
    Replayed {
        receipt: TransportReceipt,
        from: String,
    },
    RetryWithLease {
        expected_old: Option<String>,
    },
    Ambiguous,
    BindingRejected,
}

/// Host implementation must durably create records exclusively and return the exact
/// immutable record on read; a missing or corrupt record is not a replay.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct JournalStoreError;

pub trait TransportJournalStore {
    fn create(&mut self, key: &str, record: &TransportJournal) -> Result<(), JournalStoreError>;
    fn read(&mut self, key: &str) -> Result<Option<TransportJournal>, JournalStoreError>;
}

impl TransportJournal {
    /// Digest canonical serde field order, including all binding and destination fields.
    pub fn receipt(&self, journal_key: &str) -> Result<TransportReceipt, serde_json::Error> {
        let bytes = serde_json::to_vec(self)?;
        Ok(TransportReceipt {
            journal_key: journal_key.to_owned(),
            journal_digest: crate::commit::digest(&bytes),
            operation_token: self.operation_token.clone(),
            candidate: self.candidate.clone(),
            remote_ref: self.remote_ref.clone(),
        })
    }

    /// Recovery is allowed only for the same execution or a trusted table predecessor.
    /// The expected old tip permits a leased retry; any other tip is ambiguous.
    pub fn replay(
        &self,
        key: &str,
        expected: &TransportJournal,
        live_tip: Option<&str>,
    ) -> ReplayDisposition {
        let b = &self.binding;
        let current = &expected.binding;
        let lineage = b.step_execution_id == current.step_execution_id
            || current.predecessors.contains(&b.step_execution_id);
        if self.schema_version != 2
            || expected.schema_version != 2
            || self.destination_digest != expected.destination_digest
            || self.committed_receipt_digest.is_empty()
            || self.committed_receipt_digest != expected.committed_receipt_digest
            || self.remote != expected.remote
            || self.remote_ref != expected.remote_ref
            || self.candidate != expected.candidate
            || self.expected_old != expected.expected_old
            || self.operation_token != expected.operation_token
            || b.attempt == 0
            || current.attempt < b.attempt
            || !lineage
            || b.repository != current.repository
            || b.workflow_execution_id != current.workflow_execution_id
            || b.workflow_id != current.workflow_id
            || b.step_id != current.step_id
            || b.route != current.route
            || b.chain_id != current.chain_id
            || b.capability_digest != current.capability_digest
        {
            return ReplayDisposition::BindingRejected;
        }
        if live_tip != Some(self.candidate.as_str()) {
            return if live_tip == self.expected_old.as_deref() {
                ReplayDisposition::RetryWithLease {
                    expected_old: self.expected_old.clone(),
                }
            } else {
                ReplayDisposition::Ambiguous
            };
        }
        match self.receipt(key) {
            Ok(receipt) => ReplayDisposition::Replayed {
                receipt,
                from: b.step_execution_id.clone(),
            },
            Err(_) => ReplayDisposition::Ambiguous,
        }
    }
}
