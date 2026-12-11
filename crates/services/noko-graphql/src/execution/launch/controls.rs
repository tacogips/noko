use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;

/// Host-only launch controls; these are never decoded from GraphQL input.
#[derive(Default)]
pub struct LaunchControls {
    pub cancel: Option<CancellationToken>,
    pub session_started: Option<oneshot::Sender<String>>,
}
