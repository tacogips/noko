//! Apple synthesis is unavailable on non-macOS hosts.
use super::{Ports, invalid};
use noko_fsafe::{Identity, Root};
use noko_session::AdapterError;
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

#[derive(Clone)]
pub(in crate::builtin_execution) struct AppleSay {
    pub identity: Identity,
}
impl AppleSay {
    pub(in crate::builtin_execution) fn admit() -> Result<Self, AdapterError> {
        Err(invalid())
    }
}
pub(super) async fn synthesize(
    _: &str,
    _: Option<&str>,
    _: Arc<Root>,
    _: &Ports,
    _: Duration,
    _: &CancellationToken,
) -> Result<Vec<u8>, AdapterError> {
    Err(invalid())
}
