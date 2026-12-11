//! Settings snapshots and host-authoritative changes.
use crate::bridge::TuiBackendMode;
/// Host-owned binary execution policy displayed by the TUI.
pub use noko_app_core::sandbox_policy::SandboxPluginBinaryPolicy;
use ratatui::{
    Frame,
    layout::Rect,
    widgets::{Block, Borders, Paragraph, Wrap},
};
use std::sync::mpsc::{SyncSender, TrySendError};
/// Settings and diagnostics supplied and redacted by the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Snapshot {
    pub profiles: Vec<String>,
    pub current_profile: String,
    pub connection: TuiBackendMode,
    pub monitor_interval: String,
    pub sandbox_ceiling: SandboxPluginBinaryPolicy,
    pub redacted_diagnostics: Vec<String>,
}
impl Default for Snapshot {
    fn default() -> Self {
        Self {
            profiles: Vec::new(),
            current_profile: String::new(),
            connection: TuiBackendMode::EmbeddedServe,
            monitor_interval: String::new(),
            sandbox_ceiling: SandboxPluginBinaryPolicy::default(),
            redacted_diagnostics: Vec::new(),
        }
    }
}
/// Changes are validated and persisted by the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    SelectProfile(String),
    SwitchConnection(TuiBackendMode),
    SetMonitorInterval(String),
    SetSandboxCeiling(SandboxPluginBinaryPolicy),
}
/// Queue a settings request without blocking.
pub fn submit(sender: &SyncSender<Action>, action: Action) -> Result<(), TrySendError<Action>> {
    super::submit(sender, action)
}
/// Render connection, policy and redacted diagnostic settings.
pub fn render(frame: &mut Frame<'_>, area: Rect, data: &Snapshot) {
    let mut lines = vec![
        format!(
            "Current profile: {} | Profiles: {}",
            data.current_profile,
            data.profiles.join(", ")
        ),
        format!("Connection: {:?}", data.connection),
        format!("D27 monitor interval: {}", data.monitor_interval),
        format!("D24 sandbox ceiling: {:?}", data.sandbox_ceiling),
        "Redacted diagnostics:".into(),
    ];
    lines.extend(data.redacted_diagnostics.iter().cloned());
    frame.render_widget(
        Paragraph::new(lines.join("\n"))
            .wrap(Wrap { trim: false })
            .block(Block::default().borders(Borders::ALL).title("Settings")),
        area,
    );
}
