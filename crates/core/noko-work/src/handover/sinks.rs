//! Injectable handover sinks and their durable publication references.
use crate::{error::WorkError, handover::model::HandoverPacket, workspace::WorkspaceFuture};
use serde::{Deserialize, Serialize};

/// Reference to a successful handover publication.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SinkRef {
    pub sink_id: String,
    pub location: String,
}

/// An externally supplied publication sink. Implementations own transport details.
pub trait Sink: Send + Sync {
    fn id(&self) -> &str;
    fn publish<'a>(&'a self, packet: &'a HandoverPacket) -> WorkspaceFuture<'a, SinkRef>;
}

/// Failure of a sink, recorded as publication evidence after the packet is sealed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PublicationFailure {
    pub sink_id: String,
    pub message: String,
}

impl PublicationFailure {
    pub(crate) fn new(sink_id: &str, error: WorkError) -> Self {
        Self {
            sink_id: sink_id.to_owned(),
            message: error.to_string(),
        }
    }
}
