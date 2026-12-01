//! Shared reader command execution for the production entrypoint and process tests.
use noko_plugin_gmail_core::message::{MessageError, MessageTransport};
use tokio_util::sync::CancellationToken;

pub async fn execute(
    args: &[String],
    token: &str,
    client: &impl MessageTransport,
    cancel: &CancellationToken,
) -> Result<String, MessageError> {
    noko_plugin_gmail_core::message::run_reader(args, token, client, cancel)
        .await
        .map(|output| output.to_string())
}
