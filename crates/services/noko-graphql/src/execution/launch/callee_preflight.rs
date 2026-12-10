//! Host port that prepares external callees before a session is admitted.
use super::*;

/// Future returned by host-owned external callee admission.
pub type ExternalCalleePreflightFuture<'a> = std::pin::Pin<
    Box<
        dyn std::future::Future<
                Output = Result<
                    Option<Arc<dyn noko_runner::runner::fanout::external::ExternalCalleeResolver>>,
                    ExecutionRejection,
                >,
            > + Send
            + 'a,
    >,
>;

/// Request-scoped preparation of external callees before session admission.
pub trait ExternalCalleePreflight: Send + Sync + 'static {
    fn prepare<'a>(
        &'a self,
        principal: &'a ExecutionPrincipal,
        workflow: &'a WorkflowDefinition,
        resume: bool,
    ) -> ExternalCalleePreflightFuture<'a>;
}
