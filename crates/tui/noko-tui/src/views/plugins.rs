//! Plugin catalog and host-authoritative control requests.
use ratatui::{
    Frame,
    layout::Rect,
    widgets::{Block, Borders, Paragraph, Wrap},
};
use std::sync::mpsc::{SyncSender, TrySendError};
/// Plugin state and already-redacted log messages from the host.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Plugin {
    pub id: String,
    pub name: String,
    pub enabled: bool,
    pub pinned_actions: Vec<String>,
    pub sandbox_preview: super::settings::SandboxPluginBinaryPolicy,
    pub redacted_log: Vec<String>,
}
/// The host enforces installation, trust, and sandbox policy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    Install { id: String },
    Link { path: String },
    Enable { id: String },
    Disable { id: String },
    RunPinned { id: String, action: String },
}
/// Queue a request without blocking.
pub fn submit(sender: &SyncSender<Action>, action: Action) -> Result<(), TrySendError<Action>> {
    super::submit(sender, action)
}
/// Maximum matching plugins displayed at once.
pub const SEARCH_LIMIT: usize = 100;
/// Maximum recent redacted log lines displayed per plugin.
pub const LOG_TAIL_LIMIT: usize = 50;

/// Render catalog entries matching a case-insensitive search.
pub fn render(frame: &mut Frame<'_>, area: Rect, plugins: &[Plugin], query: &str) {
    render_scrolled(frame, area, plugins, query, 0);
}

/// Render a bounded search page and recent log tails with a vertical offset.
pub fn render_scrolled(
    frame: &mut Frame<'_>,
    area: Rect,
    plugins: &[Plugin],
    query: &str,
    scroll: u16,
) {
    render_page(frame, area, plugins, query, 0, scroll);
}

/// Render one bounded page of matching plugins, with independent log scrolling.
pub fn render_page(
    frame: &mut Frame<'_>,
    area: Rect,
    plugins: &[Plugin],
    query: &str,
    search_offset: usize,
    scroll: u16,
) {
    let query = query.to_lowercase();
    let mut lines = Vec::new();
    for plugin in plugins
        .iter()
        .filter(|p| p.name.to_lowercase().contains(&query) || p.id.to_lowercase().contains(&query))
        .skip(search_offset)
        .take(SEARCH_LIMIT)
    {
        lines.push(format!(
            "{} ({}) [{}]",
            plugin.name,
            plugin.id,
            if plugin.enabled {
                "enabled"
            } else {
                "disabled"
            }
        ));
        lines.push(format!(
            "Pinned: {} | D24: {:?}",
            plugin.pinned_actions.join(", "),
            plugin.sandbox_preview
        ));
        lines.extend(
            plugin
                .redacted_log
                .iter()
                .skip(plugin.redacted_log.len().saturating_sub(LOG_TAIL_LIMIT))
                .cloned(),
        );
    }
    frame.render_widget(
        Paragraph::new(lines.join("\n"))
            .scroll((scroll, 0))
            .wrap(Wrap { trim: false })
            .block(Block::default().borders(Borders::ALL).title("Plugins")),
        area,
    );
}
