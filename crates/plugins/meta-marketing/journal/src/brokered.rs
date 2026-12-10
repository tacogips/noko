//! Authenticated trusted-head synchronization.
use noko_plugin_meta_trustedhead::{Request, request};
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use std::{
    io,
    path::{Path, PathBuf},
};

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Intent {
    old: String,
    new: String,
    name: String,
    record: Vec<u8>,
}

fn intent_head(bytes: &[u8]) -> String {
    let hash: String = digest(&SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    format!("pending:{hash}")
}

/// Authenticated broker endpoint for journal head synchronization.
pub struct BrokeredJournal {
    socket: PathBuf,
    broker_uid: u32,
    #[cfg(any(test, feature = "formal-hooks"))]
    test_head: Option<std::sync::Mutex<Option<String>>>,
}
impl BrokeredJournal {
    /// Configure the broker socket and its expected operating-system UID.
    #[must_use]
    pub fn new(socket: &Path, broker_uid: u32) -> Self {
        Self {
            socket: socket.to_path_buf(),
            broker_uid,
            #[cfg(any(test, feature = "formal-hooks"))]
            test_head: None,
        }
    }
    /// Prepare a mutation while anchoring all local journal state in the broker.
    pub async fn prepare(
        &self,
        journal: &crate::DurableJournal,
        identity: &str,
    ) -> Result<(), crate::JournalError> {
        let _lock = journal.try_lock()?;
        let old = self.check_anchor(journal).await?;
        let (name, record, _) = journal.proposed_prepare_locked(identity)?;
        self.commit_transition(journal, old, name, record).await
    }

    /// Advance a mutation and update the trusted head by a single CAS.
    pub async fn advance(
        &self,
        journal: &crate::DurableJournal,
        identity: &str,
        event: crate::JournalEvent,
    ) -> Result<crate::MutationState, crate::JournalError> {
        let _lock = journal.try_lock()?;
        let old = self.check_anchor(journal).await?;
        let (name, record, state) = journal.proposed_advance_locked(identity, event)?;
        self.commit_transition(journal, old, name, record).await?;
        Ok(state)
    }

    async fn check_anchor(
        &self,
        journal: &crate::DurableJournal,
    ) -> Result<String, crate::JournalError> {
        let (mut local, mut empty) = journal.state_digest_locked()?;
        let mut remote = self
            .read_head()
            .await
            .map_err(|_| crate::JournalError::BrokerMismatch)?;
        if remote
            .as_deref()
            .is_some_and(|head| head.starts_with("pending:"))
        {
            self.recover_pending(journal, remote.as_deref().unwrap_or_default())
                .await?;
            (local, empty) = journal.state_digest_locked()?;
            remote = self
                .read_head()
                .await
                .map_err(|_| crate::JournalError::BrokerMismatch)?;
        }
        if remote.is_none() && empty {
            self.compare_and_set_head(None, local.clone())
                .await
                .map_err(|_| crate::JournalError::BrokerMismatch)?;
        } else if remote.as_deref() != Some(local.as_str()) {
            return Err(crate::JournalError::BrokerMismatch);
        }
        Ok(local)
    }

    async fn commit_transition(
        &self,
        journal: &crate::DurableJournal,
        old: String,
        name: String,
        record: Vec<u8>,
    ) -> Result<(), crate::JournalError> {
        let (new, _) = journal.digest_override_locked(Some((&name, &record)))?;
        let intent = Intent {
            old: old.clone(),
            new,
            name,
            record,
        };
        let bytes = serde_json::to_vec(&intent)?;
        journal.write_recovery_file(".pending", &bytes)?;
        let pending = intent_head(&bytes);
        self.compare_and_set_head(Some(old), pending.clone())
            .await
            .map_err(|_| crate::JournalError::BrokerMismatch)?;
        self.recover_pending(journal, &pending).await
    }

    async fn recover_pending(
        &self,
        journal: &crate::DurableJournal,
        pending: &str,
    ) -> Result<(), crate::JournalError> {
        let bytes = journal
            .read_recovery_file(".pending")
            .map_err(|_| crate::JournalError::BrokerMismatch)?;
        if intent_head(&bytes) != pending {
            return Err(crate::JournalError::BrokerMismatch);
        }
        let intent: Intent =
            serde_json::from_slice(&bytes).map_err(|_| crate::JournalError::BrokerMismatch)?;
        if intent.name.len() != 64
            || !intent.name.bytes().all(|b| b.is_ascii_hexdigit())
            || intent.record.len() > 1024 * 1024
        {
            return Err(crate::JournalError::BrokerMismatch);
        }
        let (local, _) = journal.state_digest_locked()?;
        let (proposed, _) = journal.digest_override_locked(Some((&intent.name, &intent.record)))?;
        if proposed != intent.new || (local != intent.old && local != intent.new) {
            return Err(crate::JournalError::BrokerMismatch);
        }
        // Re-read before changing local state; the CAS below still arbitrates races.
        if self
            .read_head()
            .await
            .map_err(|_| crate::JournalError::BrokerMismatch)?
            .as_deref()
            != Some(pending)
        {
            return Err(crate::JournalError::BrokerMismatch);
        }
        if local == intent.old {
            journal.write_recovery_file(&intent.name, &intent.record)?;
        }
        let (actual, _) = journal.state_digest_locked()?;
        if actual != intent.new {
            return Err(crate::JournalError::BrokerMismatch);
        }
        self.compare_and_set_head(Some(pending.to_owned()), intent.new)
            .await
            .map_err(|_| crate::JournalError::BrokerMismatch)
    }

    /// Read a local state only after verifying its trusted broker anchor.
    pub async fn state(
        &self,
        journal: &crate::DurableJournal,
        identity: &str,
    ) -> Result<crate::MutationState, crate::JournalError> {
        let _lock = journal.try_lock()?;
        self.check_anchor(journal).await?;
        journal.state_locked(identity)
    }

    /// Read the head after verifying the broker peer identity.
    pub async fn read_head(&self) -> io::Result<Option<String>> {
        #[cfg(any(test, feature = "formal-hooks"))]
        if let Some(head) = &self.test_head {
            return Ok(head.lock().unwrap().clone());
        }
        let response = request(
            &self.socket,
            self.broker_uid,
            &Request::ReadHead { schema: 1 },
        )
        .await?;
        if !response.ok {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "broker denied",
            ));
        }
        Ok(response.head)
    }
    /// Synchronize a single head change; a stale expected head fails closed.
    pub async fn compare_and_set_head(
        &self,
        expected: Option<String>,
        next: String,
    ) -> io::Result<()> {
        if next.is_empty() {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "empty head"));
        }
        #[cfg(any(test, feature = "formal-hooks"))]
        if let Some(head) = &self.test_head {
            let mut head = head.lock().unwrap();
            if *head != expected {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "broker head mismatch",
                ));
            }
            *head = Some(next);
            return Ok(());
        }
        let response = request(
            &self.socket,
            self.broker_uid,
            &Request::CompareAndSetHead {
                schema: 1,
                expected,
                next: next.clone(),
            },
        )
        .await?;
        if !response.ok || response.head.as_deref() != Some(next.as_str()) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "broker head mismatch",
            ));
        }
        Ok(())
    }
}

#[cfg(feature = "formal-hooks")]
pub(crate) async fn formal_recover(path: &Path, phase: &str) -> Result<bool, crate::JournalError> {
    let journal = crate::DurableJournal::open(path)?;
    let broker = BrokeredJournal {
        socket: PathBuf::new(),
        broker_uid: 0,
        test_head: Some(std::sync::Mutex::new(None)),
    };
    broker.prepare(&journal, "before").await?;
    broker.prepare(&journal, "record").await?;
    let old = broker
        .read_head()
        .await
        .map_err(|_| crate::JournalError::BrokerMismatch)?
        .ok_or(crate::JournalError::BrokerMismatch)?;
    let (name, record, _) =
        journal.proposed_advance_locked("record", crate::JournalEvent::BeginSend)?;
    let (new, _) = journal.digest_override_locked(Some((&name, &record)))?;
    let intent = Intent {
        old: old.clone(),
        new: new.clone(),
        name,
        record,
    };
    let bytes = serde_json::to_vec(&intent)?;
    let pending = intent_head(&bytes);
    journal.write_recovery_file(".pending", &bytes)?;
    broker
        .compare_and_set_head(Some(old), pending.clone())
        .await
        .map_err(|_| crate::JournalError::BrokerMismatch)?;
    if phase == "new" {
        journal.write_recovery_file(&intent.name, &intent.record)?;
    }
    let supplied = if phase == "forged" {
        "pending:forged"
    } else {
        &pending
    };
    let recovered = broker.recover_pending(&journal, supplied).await.is_ok();
    if recovered {
        let head = broker
            .read_head()
            .await
            .map_err(|_| crate::JournalError::BrokerMismatch)?;
        drop(journal);
        let reopened = crate::DurableJournal::open(path)?;
        if head.as_deref() != Some(new.as_str())
            || reopened.state("before")? != crate::MutationState::Prepared
            || reopened.state("record")? != crate::MutationState::InFlight
        {
            return Err(crate::JournalError::BrokerMismatch);
        }
    }
    Ok(recovered)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn mock_broker() -> BrokeredJournal {
        BrokeredJournal {
            socket: PathBuf::new(),
            broker_uid: 0,
            test_head: Some(std::sync::Mutex::new(None)),
        }
    }

    #[tokio::test]
    async fn recovery_after_each_persistence_boundary() {
        for checkpoint in 0..=3 {
            let dir = tempfile::tempdir().unwrap();
            let journal = crate::DurableJournal::open(&dir.path().join("journal")).unwrap();
            let broker = mock_broker();
            broker.prepare(&journal, "record").await.unwrap();
            let old = broker.read_head().await.unwrap().unwrap();
            let (name, record, _) = journal
                .proposed_advance_locked("record", crate::JournalEvent::BeginSend)
                .unwrap();
            let (new, _) = journal
                .digest_override_locked(Some((&name, &record)))
                .unwrap();
            let intent = Intent {
                old: old.clone(),
                new: new.clone(),
                name,
                record,
            };
            let bytes = serde_json::to_vec(&intent).unwrap();
            let pending = intent_head(&bytes);
            journal.write_recovery_file(".pending", &bytes).unwrap();
            if checkpoint >= 1 {
                broker
                    .compare_and_set_head(Some(old), pending.clone())
                    .await
                    .unwrap();
            }
            if checkpoint >= 2 {
                journal
                    .write_recovery_file(&intent.name, &intent.record)
                    .unwrap();
            }
            if checkpoint >= 3 {
                broker
                    .compare_and_set_head(Some(pending), new)
                    .await
                    .unwrap();
            }
            let state = broker.state(&journal, "record").await.unwrap();
            assert_eq!(
                state,
                if checkpoint == 0 {
                    crate::MutationState::Prepared
                } else {
                    crate::MutationState::InFlight
                }
            );
        }
    }

    #[tokio::test]
    async fn forged_pending_intent_fails_closed() {
        let dir = tempfile::tempdir().unwrap();
        let journal = crate::DurableJournal::open(&dir.path().join("journal")).unwrap();
        let broker = mock_broker();
        broker.prepare(&journal, "record").await.unwrap();
        let old = broker.read_head().await.unwrap().unwrap();
        broker
            .compare_and_set_head(Some(old), "pending:forged".into())
            .await
            .unwrap();
        assert!(matches!(
            broker.state(&journal, "record").await,
            Err(crate::JournalError::BrokerMismatch)
        ));
    }

    #[tokio::test]
    async fn unavailable_broker_denies_local_mutation() {
        let dir = tempfile::tempdir().unwrap();
        let journal = crate::DurableJournal::open(&dir.path().join("journal")).unwrap();
        let broker = BrokeredJournal::new(&dir.path().join("missing"), 1);
        assert!(matches!(
            broker.prepare(&journal, "record").await,
            Err(crate::JournalError::BrokerMismatch)
        ));
        assert!(journal.state("record").is_err());
    }
    #[tokio::test]
    async fn empty_head_is_denied_before_connecting() {
        let broker = BrokeredJournal::new(Path::new("/does-not-exist"), 1);
        assert_eq!(
            broker
                .compare_and_set_head(None, String::new())
                .await
                .unwrap_err()
                .kind(),
            io::ErrorKind::InvalidInput
        );
    }
}
