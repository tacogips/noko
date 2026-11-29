//! Ordered, cancellation-aware handover publication.
use super::{
    builder::bounded_packet_bytes,
    model::HandoverPacket,
    sinks::{PublicationFailure, Sink, SinkRef},
};
use crate::{error::WorkError, workspace::WorkspaceFuture};
use tokio_util::sync::CancellationToken;

/// Operations supplied by the composition layer for durable packet handling.
/// `prepare` publishes deliverables and builds the unsealed packet; `seal` must
/// atomically persist the packet and related handover records.
pub trait HandoverOperations: Send + Sync {
    fn prepare(&self) -> WorkspaceFuture<'_, HandoverPacket>;
    fn seal<'a>(&'a self, packet: &'a HandoverPacket) -> WorkspaceFuture<'a, ()>;
    fn record_sink<'a>(
        &'a self,
        packet: &'a HandoverPacket,
        reference: &'a SinkRef,
    ) -> WorkspaceFuture<'a, ()>;
    fn record_publication_failure<'a>(
        &'a self,
        packet: &'a HandoverPacket,
        failure: &'a PublicationFailure,
    ) -> WorkspaceFuture<'a, ()>;
}

/// References recorded before cancellation and whether fanout was cancelled.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SealOutcome {
    pub references: Vec<SinkRef>,
    pub cancelled: bool,
}

/// Runs preparation, durable sealing and ordered sink fanout.
pub struct HandoverCoordinator<'a> {
    pub operations: &'a dyn HandoverOperations,
    pub sinks: &'a [&'a dyn Sink],
}

impl HandoverCoordinator<'_> {
    /// Seal before publishing; failed sinks produce evidence and do not undo the seal.
    pub async fn seal(&self, cancellation: &CancellationToken) -> Result<SealOutcome, WorkError> {
        let packet = self
            .operations
            .prepare()
            .await?
            .sealed()
            .map_err(|error| WorkError(error.to_string()))?;
        bounded_packet_bytes(&packet).map_err(|error| WorkError(error.to_string()))?;
        self.operations.seal(&packet).await?;
        let mut references = Vec::new();
        for sink in self.sinks {
            if cancellation.is_cancelled() {
                return Ok(SealOutcome {
                    references,
                    cancelled: true,
                });
            }
            match sink.publish(&packet).await {
                Ok(reference) => {
                    self.operations.record_sink(&packet, &reference).await?;
                    references.push(reference);
                }
                Err(error) => {
                    let failure = PublicationFailure::new(sink.id(), error);
                    self.operations
                        .record_publication_failure(&packet, &failure)
                        .await?;
                }
            }
        }
        Ok(SealOutcome {
            references,
            cancelled: cancellation.is_cancelled(),
        })
    }
}
