//! Boundary for dispatching a placed node to the distributed executor.

use std::{future::Future, pin::Pin};

use chrono::{DateTime, Utc};
use noko_distributed::{
    dispatch::QueuedNodeExecutor,
    model::{JobResult, NodeRequest},
};
use tokio_util::sync::CancellationToken;

/// Failure returned by a distributed node executor.
#[derive(Debug, thiserror::Error)]
#[error("placed node execution failed: {0}")]
pub struct PlacedExecutionError(pub String);

/// Object-safe execution boundary for placed nodes.
pub trait DistributedNodeExecutor: Send + Sync {
    fn execute(
        &self,
        request: NodeRequest,
        deadline: Option<DateTime<Utc>>,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<JobResult, PlacedExecutionError>> + Send + '_>>;
}

impl DistributedNodeExecutor for QueuedNodeExecutor {
    fn execute(
        &self,
        request: NodeRequest,
        deadline: Option<DateTime<Utc>>,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<JobResult, PlacedExecutionError>> + Send + '_>> {
        Box::pin(async move {
            QueuedNodeExecutor::execute(self, request, deadline, cancel)
                .await
                .map_err(PlacedExecutionError)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn queued_executor_implements_object_safe_boundary() {
        fn accepts_executor(_: Option<&dyn DistributedNodeExecutor>) {}
        fn assert_executor<T: DistributedNodeExecutor>() {}
        accepts_executor(None);
        assert_executor::<QueuedNodeExecutor>();
    }
}
