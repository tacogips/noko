//! Authenticated trusted-head synchronization.
use noko_plugin_meta_trustedhead::{Request, request};
use std::{
    io,
    path::{Path, PathBuf},
};

/// Authenticated broker endpoint for journal head synchronization.
pub struct BrokeredJournal {
    socket: PathBuf,
    broker_uid: u32,
}
impl BrokeredJournal {
    /// Configure the broker socket and its expected operating-system UID.
    #[must_use]
    pub fn new(socket: &Path, broker_uid: u32) -> Self {
        Self {
            socket: socket.to_path_buf(),
            broker_uid,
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
        journal.prepare_locked(identity)?;
        self.commit_anchor(journal, old).await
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
        let state = journal.advance_locked(identity, event)?;
        self.commit_anchor(journal, old).await?;
        Ok(state)
    }

    async fn check_anchor(
        &self,
        journal: &crate::DurableJournal,
    ) -> Result<String, crate::JournalError> {
        let (local, empty) = journal.state_digest_locked()?;
        let remote = self
            .read_head()
            .await
            .map_err(|_| crate::JournalError::BrokerMismatch)?;
        if remote.is_none() && empty {
            self.compare_and_set_head(None, local.clone())
                .await
                .map_err(|_| crate::JournalError::BrokerMismatch)?;
        } else if remote.as_deref() != Some(local.as_str()) {
            return Err(crate::JournalError::BrokerMismatch);
        }
        Ok(local)
    }

    async fn commit_anchor(
        &self,
        journal: &crate::DurableJournal,
        old: String,
    ) -> Result<(), crate::JournalError> {
        let (new, _) = journal.state_digest_locked()?;
        self.compare_and_set_head(Some(old), new)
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

#[cfg(test)]
mod tests {
    use super::*;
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
