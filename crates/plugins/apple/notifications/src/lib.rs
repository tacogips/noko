#![forbid(unsafe_code)]
//! Notification operations through an injectable helper or automation fallback.

pub mod bplist;
mod transport;
pub mod usernoted;
pub use transport::{HelperTransport, OsaFallbackTransport};

use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_notifier_helper::{Operation, PROTOCOL_VERSION};
pub use noko_plugin_apple_notifier_helper::{Request, Response};
use serde_json::{Map, Value};

/// Synchronous notification protocol boundary.
pub trait NotifierTransport {
    fn call(&self, request: &Request) -> Result<Response, AppleError>;
}

/// Domain gate and transport selection for notification operations.
pub struct NotificationsService<'a> {
    config: &'a AppleConfig,
    transport: &'a dyn NotifierTransport,
}
impl<'a> NotificationsService<'a> {
    pub fn new(
        config: &'a AppleConfig,
        helper: Option<&'a dyn NotifierTransport>,
        fallback: &'a dyn NotifierTransport,
    ) -> Self {
        Self {
            config,
            transport: helper.unwrap_or(fallback),
        }
    }
    fn execute(
        &self,
        operation: Operation,
        arguments: Map<String, Value>,
    ) -> Result<Response, AppleError> {
        if !self.config.domains.notifications {
            return Err(AppleError::coded(
                ErrorCode::DomainDisabled,
                "Notifications are disabled",
            ));
        }
        self.transport.call(&Request {
            protocol_version: PROTOCOL_VERSION,
            operation,
            arguments,
        })
    }
    pub fn post(&self, arguments: Map<String, Value>) -> Result<Response, AppleError> {
        self.execute(Operation::Post, arguments)
    }
    pub fn list(&self) -> Result<Response, AppleError> {
        self.execute(Operation::List, Map::new())
    }
    pub fn dismiss(&self, id: &str) -> Result<Response, AppleError> {
        self.execute(
            Operation::Dismiss,
            Map::from_iter([("id".into(), Value::String(id.into()))]),
        )
    }
    pub fn dismiss_all(&self) -> Result<Response, AppleError> {
        self.execute(Operation::DismissAll, Map::new())
    }
    pub fn settings(&self) -> Result<Response, AppleError> {
        self.execute(Operation::Settings, Map::new())
    }
}
