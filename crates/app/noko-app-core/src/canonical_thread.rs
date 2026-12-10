//! Host-owned canonical conversation loaded from durable research state.

use noko_orchestrator::{
    ids::{OutputRefId, ThreadRef},
    knowledge_bot::{ResearchThreadStore, TurnRole},
};

/// Text admitted by the host thread producer. Its constructor is private.
pub struct CanonicalText(String);

impl CanonicalText {
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// A trusted stored turn. Drone content is represented only by its opaque ID.
pub enum CanonicalTurn {
    Text(CanonicalText),
    DroneOutputRef(OutputRefId),
}

/// A canonical thread assembled from durable host state, not client payloads.
pub struct CanonicalThread {
    id: ThreadRef,
    turns: Vec<CanonicalTurn>,
}

impl CanonicalThread {
    pub fn read(store: &ResearchThreadStore, thread: ThreadRef) -> Result<Self, HostThreadError> {
        if store
            .get(thread)
            .map_err(|_| HostThreadError::Storage)?
            .is_none()
        {
            return Err(HostThreadError::MissingThread);
        }
        let records = store.turns(thread).map_err(|_| HostThreadError::Storage)?;
        let mut turns = Vec::with_capacity(records.len());
        for record in records {
            if record.seq != turns.len() as u64 + 1 {
                return Err(HostThreadError::InvalidTurn);
            }
            turns.push(match record.role {
                TurnRole::User | TurnRole::Bot if record.drone_id.is_none() => {
                    CanonicalTurn::Text(CanonicalText(record.text))
                }
                TurnRole::DroneRef if record.drone_id.is_some() => CanonicalTurn::DroneOutputRef(
                    record
                        .text
                        .parse()
                        .map_err(|_| HostThreadError::InvalidTurn)?,
                ),
                _ => return Err(HostThreadError::InvalidTurn),
            });
        }
        Ok(Self { id: thread, turns })
    }

    /// The durable identity of the thread from which these turns were read.
    #[must_use]
    pub fn id(&self) -> ThreadRef {
        self.id
    }

    #[must_use]
    pub fn turns(&self) -> &[CanonicalTurn] {
        &self.turns
    }
}

/// Errors omit potentially sensitive thread content.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostThreadError {
    Storage,
    MissingThread,
    InvalidTurn,
}
