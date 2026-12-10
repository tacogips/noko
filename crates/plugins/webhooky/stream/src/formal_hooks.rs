//! Thin access to the stream frame implementation for formal comparison.

use noko_plugin_webhooky_core::WebhookyError;
use tokio::io::DuplexStream;

/// Read one server frame from an in-memory socket.
pub async fn read_frame(socket: DuplexStream) -> Result<(bool, u8, Vec<u8>), WebhookyError> {
    let mut socket: super::Socket = Box::new(socket);
    super::read_frame(&mut socket).await
}

/// Write one client control frame to an in-memory socket.
pub async fn write_frame(
    socket: DuplexStream,
    opcode: u8,
    payload: &[u8],
) -> Result<(), WebhookyError> {
    let mut socket: super::Socket = Box::new(socket);
    super::write_frame(&mut socket, opcode, payload).await
}
