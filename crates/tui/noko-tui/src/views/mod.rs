//! Terminal views driven by host-provided snapshots.
pub mod agents_mesh;
pub mod bot_chat;
pub mod drone_inspector;
pub mod needs_you;
pub mod plugins;
pub mod settings;
pub mod tasks_knowledge;
pub mod workflows;

/// Queue a host request without blocking the UI thread.
pub fn submit<T>(
    sender: &std::sync::mpsc::SyncSender<T>,
    request: T,
) -> Result<(), std::sync::mpsc::TrySendError<T>> {
    sender.try_send(request)
}

#[cfg(test)]
mod tests {
    use super::submit;
    use std::sync::mpsc::{self, TrySendError};

    #[test]
    fn submit_preserves_requests_on_full_and_disconnected_channels() {
        let (sender, receiver) = mpsc::sync_channel(1);
        assert_eq!(submit(&sender, 1), Ok(()));
        assert_eq!(submit(&sender, 2), Err(TrySendError::Full(2)));
        drop(receiver);
        assert_eq!(submit(&sender, 3), Err(TrySendError::Disconnected(3)));
    }
}
