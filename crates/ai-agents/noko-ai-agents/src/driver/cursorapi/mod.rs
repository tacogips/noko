//! CursorApi HTTP vendor driver.
use crate::core::{AgentError, SessionConfig};
use crate::driver::httpturn::StreamingHttpTransport;
use crate::driver::openai::{HttpVendor, VendorSession};
use crate::executor::{BoxFuture, ClientHandle, Executor, Session};
use noko_clock::Clock;
use std::sync::Arc;

pub struct CursorApiDriver {
    transport: Arc<dyn StreamingHttpTransport>,
    clock: Arc<dyn Clock>,
}
impl CursorApiDriver {
    pub fn new(transport: Arc<dyn StreamingHttpTransport>, clock: Arc<dyn Clock>) -> Self {
        Self { transport, clock }
    }
}
impl Executor for CursorApiDriver {
    fn open_session(
        &self,
        config: SessionConfig,
        _client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        let session = VendorSession::new(
            HttpVendor::CursorApi,
            config,
            self.transport.clone(),
            self.clock.clone(),
        );
        Box::pin(async move { Ok(Box::new(session) as Box<dyn Session>) })
    }
}
