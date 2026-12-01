//! Primitives for binding supervised transport to host-owned evidence.
//!
//! These helpers do not install a catalog route. Callers must obtain the repository
//! identity and snapshot under host custody and load receipts from the owned store.
use crate::git_transport_host::VerifiedTransportRepositoryGrant;
use noko_gitexec::{DurableTransportResult, TransportDisposition, TransportSnapshot};
use noko_session::{AdapterError, ExecutionId, GitDisposition, GitFinalizationReceipt, GitRoute};
use ring::digest::{SHA256, digest};

fn denied() -> AdapterError {
    AdapterError("Git transport unauthorized or unavailable".into())
}

/// Compute the capability only from a supervised, admitted repository grant.
pub fn capability_digest(
    grant: &VerifiedTransportRepositoryGrant,
    base: &str,
) -> Result<String, AdapterError> {
    grant.capability_digest(base)
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn valid_hash(value: &str) -> bool {
    matches!(value.len(), 40 | 64)
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Reconcile a selected private commit receipt against the owner's persisted receipts.
/// The returned digest binds every receipt field into the transport journal.
pub fn committed_receipt_digest(
    snapshot: &TransportSnapshot,
    selected: &GitFinalizationReceipt,
    persisted: &[GitFinalizationReceipt],
) -> Result<String, AdapterError> {
    if selected.route != GitRoute::Commit
        || !persisted.iter().any(|receipt| receipt == selected)
        || selected.candidate != snapshot.head
        || snapshot.expected_head != snapshot.head
        || !valid_hash(&selected.candidate)
        || selected.journal_key.is_empty()
        || selected.operation_token.is_empty()
        || selected.journal_digest.len() != 64
        || !valid_hash(&selected.journal_digest)
        || selected.binding_execution_id.is_none()
        || selected.remote_ref.is_some()
    {
        return Err(denied());
    }
    let bytes = serde_json::to_vec(selected).map_err(|_| denied())?;
    Ok(hex(digest(&SHA256, &bytes).as_ref()))
}

/// Convert durable transport results into private runner evidence, never public output.
/// A replay is accepted only from a trusted predecessor in the runner reservation.
pub fn disposition(
    route: GitRoute,
    current: &ExecutionId,
    predecessors: &[ExecutionId],
    result: DurableTransportResult,
) -> Result<GitDisposition, AdapterError> {
    if !matches!(route, GitRoute::Push | GitRoute::Publish) {
        return Err(denied());
    }
    match (
        result.result.disposition,
        result.receipt,
        result.replayed_from,
    ) {
        (
            TransportDisposition::AlreadyCurrent | TransportDisposition::ProvenRefusal,
            None,
            None,
        ) => Ok(GitDisposition::NoEffect),
        (TransportDisposition::Applied, Some(receipt), from) => {
            if receipt.candidate != result.result.head
                || receipt.remote_ref != result.result.branch
                || receipt.journal_key.is_empty()
                || receipt.operation_token.is_empty()
                || receipt.journal_digest.len() != 64
                || !valid_hash(&receipt.journal_digest)
            {
                return Err(denied());
            }
            let execution = match from {
                Some(id) => ExecutionId::new(&id).map_err(|_| denied())?,
                None => current.clone(),
            };
            let private = GitFinalizationReceipt {
                route,
                journal_key: receipt.journal_key,
                journal_digest: receipt.journal_digest,
                operation_token: receipt.operation_token,
                candidate: receipt.candidate,
                branch: result.result.branch,
                remote_ref: Some(receipt.remote_ref),
                already_committed: false,
                binding_execution_id: Some(execution.clone()),
            };
            // A journal retried within this attempt is still this attempt's effect.
            // The runner reserves Replayed for an authenticated predecessor.
            if execution == *current {
                Ok(GitDisposition::Committed { receipt: private })
            } else if predecessors.contains(&execution) {
                Ok(GitDisposition::Replayed {
                    receipt: private,
                    from: execution,
                })
            } else {
                Err(denied())
            }
        }
        _ => Err(denied()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_gitexec::{ApprovedDestination, TransportReceipt, TransportResult};

    fn snapshot() -> TransportSnapshot {
        TransportSnapshot {
            destination: ApprovedDestination {
                remote: "origin".into(),
                branch: "refs/heads/task".into(),
                url: "https://example.invalid/repo".into(),
            },
            head: "a".repeat(40),
            expected_head: "a".repeat(40),
            tracking_ref: "refs/heads/task".into(),
            behind: 0,
            parents: vec![],
            has_transport_override: false,
        }
    }

    fn commit_receipt() -> GitFinalizationReceipt {
        GitFinalizationReceipt {
            route: GitRoute::Commit,
            journal_key: "key".into(),
            journal_digest: "b".repeat(64),
            operation_token: "private".into(),
            candidate: "a".repeat(40),
            branch: "refs/heads/task".into(),
            remote_ref: None,
            already_committed: false,
            binding_execution_id: Some(ExecutionId::new("commit").unwrap()),
        }
    }

    #[test]
    fn committed_evidence_must_be_persisted_and_match_snapshot() {
        let snapshot = snapshot();
        let receipt = commit_receipt();
        let digest =
            committed_receipt_digest(&snapshot, &receipt, std::slice::from_ref(&receipt)).unwrap();
        assert_eq!(digest.len(), 64);
        assert!(committed_receipt_digest(&snapshot, &receipt, &[]).is_err());
        let mut forged = receipt.clone();
        forged.operation_token = "forged".into();
        assert!(
            committed_receipt_digest(&snapshot, &forged, std::slice::from_ref(&receipt)).is_err()
        );
        let mut stale = snapshot.clone();
        stale.head = "c".repeat(40);
        assert!(
            committed_receipt_digest(&stale, &receipt, std::slice::from_ref(&receipt)).is_err()
        );
    }

    fn result(from: Option<&str>) -> DurableTransportResult {
        DurableTransportResult {
            result: TransportResult {
                disposition: TransportDisposition::Applied,
                created: false,
                remote: "origin".into(),
                branch: "refs/heads/task".into(),
                head: "a".repeat(40),
            },
            receipt: Some(TransportReceipt {
                journal_key: "key".into(),
                journal_digest: "b".repeat(64),
                operation_token: "private".into(),
                candidate: "a".repeat(40),
                remote_ref: "refs/heads/task".into(),
            }),
            replayed_from: from.map(str::to_owned),
        }
    }

    #[test]
    fn private_replay_requires_exact_predecessor() {
        let current = ExecutionId::new("current").unwrap();
        let prior = ExecutionId::new("prior").unwrap();
        assert!(matches!(
            disposition(GitRoute::Push, &current, &[], result(None)),
            Ok(GitDisposition::Committed { .. })
        ));
        assert!(matches!(
            disposition(
                GitRoute::Publish,
                &current,
                std::slice::from_ref(&prior),
                result(Some("prior"))
            ),
            Ok(GitDisposition::Replayed { .. })
        ));
        assert!(matches!(
            disposition(GitRoute::Push, &current, &[], result(Some("current"))),
            Ok(GitDisposition::Committed { .. })
        ));
        assert!(disposition(GitRoute::Push, &current, &[], result(Some("prior"))).is_err());
        assert!(disposition(GitRoute::Commit, &current, &[prior], result(None)).is_err());
        let mut forged = result(None);
        forged.receipt.as_mut().unwrap().candidate = "d".repeat(40);
        assert!(disposition(GitRoute::Push, &current, &[], forged).is_err());
    }
}
