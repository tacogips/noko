//! OpenAI Responses API driver and shared HTTP vendor session machinery.
mod common;
mod endpoint;
mod events;
mod history;
use crate::core::{AgentError, SessionConfig};
use crate::driver::httpturn::StreamingHttpTransport;
use crate::executor::{BoxFuture, ClientHandle, Executor, Session};
pub(crate) use common::{HttpVendor, VendorSession};
use noko_clock::Clock;
use std::sync::Arc;

pub struct OpenAiDriver {
    transport: Arc<dyn StreamingHttpTransport>,
    clock: Arc<dyn Clock>,
    worker_max_tokens: Option<u32>,
}
impl OpenAiDriver {
    pub fn new(transport: Arc<dyn StreamingHttpTransport>, clock: Arc<dyn Clock>) -> Self {
        Self {
            transport,
            clock,
            worker_max_tokens: None,
        }
    }
    /// Construct a text-only worker driver with strict terminal handling.
    pub fn for_text_worker(
        transport: Arc<dyn StreamingHttpTransport>,
        clock: Arc<dyn Clock>,
        max_tokens: u32,
    ) -> Self {
        Self {
            transport,
            clock,
            worker_max_tokens: Some(max_tokens),
        }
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
        let session = match self.worker_max_tokens {
            Some(max) => session.with_worker_max_tokens(max),
            None => session,
        };
        Box::pin(async move { Ok(Box::new(session) as Box<dyn Session>) })
    }
}
