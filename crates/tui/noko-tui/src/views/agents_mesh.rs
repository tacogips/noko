//! ACP harness, autonomous pool and mesh snapshots.
use ratatui::{
    Frame,
    layout::Rect,
    widgets::{Block, Borders, Paragraph, Wrap},
};
use std::sync::mpsc::{SyncSender, TrySendError};
/// Host-normalized provider quota, in percent.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Quota {
    pub provider: String,
    pub percent: u8,
}
/// Sub-node resources reported by the host.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Node {
    pub name: String,
    pub cpu: String,
    pub ram: String,
    pub slots: String,
}
/// Dashboard data; alert evaluation remains in the deterministic host.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Snapshot {
    pub harnesses: Vec<String>,
    pub sessions: Vec<String>,
    pub routing: Vec<String>,
    pub alerts: Vec<String>,
    pub nodes: Vec<Node>,
    pub quotas: Vec<Quota>,
}
/// Request to stop an autonomous session; the host is authoritative.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KillSession {
    pub session_id: String,
}
/// Submit the kill switch without waiting for the host.
pub fn submit(
    sender: &SyncSender<KillSession>,
    request: KillSession,
) -> Result<(), TrySendError<KillSession>> {
    super::submit(sender, request)
}
/// Render harnesses, pool health, sub-nodes and clamped quota bars.
pub fn render(frame: &mut Frame<'_>, area: Rect, data: &Snapshot) {
    let mut lines = vec![
        format!("Harnesses: {}", data.harnesses.join(", ")),
        format!("Sessions: {}", data.sessions.join(", ")),
        format!("Role routing: {}", data.routing.join(", ")),
    ];
    lines.extend(data.alerts.iter().map(|a| format!("Pool alert: {a}")));
    lines.extend(data.nodes.iter().map(|n| {
        format!(
            "{} | CPU {} | RAM {} | slots {}",
            n.name, n.cpu, n.ram, n.slots
        )
    }));
    lines.extend(data.quotas.iter().map(|q| {
        let p = q.percent.min(100);
        let filled = usize::from(p / 10);
        format!(
            "{} [{}{}] {}%",
            q.provider,
            "#".repeat(filled),
            "-".repeat(10 - filled),
            p
        )
    }));
    frame.render_widget(
        Paragraph::new(lines.join("\n"))
            .wrap(Wrap { trim: false })
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .title("Agents & Mesh"),
            ),
        area,
    );
}
