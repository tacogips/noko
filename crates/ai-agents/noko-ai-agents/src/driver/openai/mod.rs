//! OpenAI Responses API driver and shared HTTP vendor session machinery.
mod common;
use crate::core::{AgentError, SessionConfig};
use crate::driver::httpturn::StreamingHttpTransport;
use crate::executor::{BoxFuture, ClientHandle, Executor, Session};
pub(crate) use common::{HttpVendor, VendorSession};
use noko_clock::Clock;
use std::sync::Arc;

pub struct OpenAiDriver {
    transport: Arc<dyn StreamingHttpTransport>,
    clock: Arc<dyn Clock>,
}
impl OpenAiDriver {
    pub fn new(transport: Arc<dyn StreamingHttpTransport>, clock: Arc<dyn Clock>) -> Self {
        Self { transport, clock }
    }
}
impl Executor for OpenAiDriver {
    fn open_session(
        &self,
        config: SessionConfig,
        _client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        let session = VendorSession::new(
            HttpVendor::OpenAi,
            config,
            self.transport.clone(),
            self.clock.clone(),
        );
        Box::pin(async move { Ok(Box::new(session) as Box<dyn Session>) })
    }
}
