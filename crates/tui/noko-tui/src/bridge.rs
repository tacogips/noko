//! Connection selection and the shared app-core bridge.
use std::path::PathBuf;
use url::Url;

pub use noko_app_core::tui_bridge::{
    HostBridge, HostCommand, HostEvent, ManualAction, ManualControl, SettingsRequest, TaskRequest,
    UiBridge, channel, snapshot_from_results,
};

/// The host to which a TUI instance is attached.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TuiBackendMode {
    /// Start a local embedded serve host.
    EmbeddedServe,
    /// Connect to a local serve daemon.
    LocalDaemon { socket_path: PathBuf },
    /// Connect to a remote serve endpoint.
    RemoteServe { endpoint: Url },
}

/// Execution mode required by every TUI connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExecutionMode {
    /// A supervised serve host.
    Serve,
}

impl TuiBackendMode {
    /// A TUI always attaches to a serve host.
    #[must_use]
    pub const fn execution_mode(&self) -> ExecutionMode {
        ExecutionMode::Serve
    }
}
