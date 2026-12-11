//! Workflow catalog snapshots and launcher requests.
use ratatui::{
    Frame,
    layout::Rect,
    widgets::{Block, Borders, Paragraph, Wrap},
};
use std::sync::mpsc::{SyncSender, TrySendError};

/// A host-supplied workflow catalog entry.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Workflow {
    pub id: String,
    pub name: String,
    pub scope: String,
    pub provenance: String,
    pub activation: String,
    pub valid: bool,
    pub digest: String,
    pub versions: Vec<String>,
}
/// Search terms and optional exact catalog filters.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Filter {
    pub query: String,
    pub scope: Option<String>,
    pub provenance: Option<String>,
    pub activation: Option<String>,
}
impl Filter {
    /// Filter the snapshot without contacting the host.
    #[must_use]
    pub fn matches(&self, workflow: &Workflow) -> bool {
        let query = self.query.to_lowercase();
        (workflow.name.to_lowercase().contains(&query)
            || workflow.id.to_lowercase().contains(&query))
            && self.scope.as_ref().is_none_or(|v| v == &workflow.scope)
            && self
                .provenance
                .as_ref()
                .is_none_or(|v| v == &workflow.provenance)
            && self
                .activation
                .as_ref()
                .is_none_or(|v| v == &workflow.activation)
    }
}
/// Host-authoritative operations; variables and version IDs are not interpreted by the view.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    Launch {
        workflow_id: String,
        variables: Vec<(String, String)>,
    },
    Diff {
        workflow_id: String,
        from: String,
        to: String,
    },
    Restore {
        workflow_id: String,
        version: String,
    },
}
/// Queue an operation without blocking the UI; the host validates it.
pub fn submit(sender: &SyncSender<Action>, action: Action) -> Result<(), TrySendError<Action>> {
    super::submit(sender, action)
}
/// Render a filtered catalog and version history.
pub fn render(frame: &mut Frame<'_>, area: Rect, workflows: &[Workflow], filter: &Filter) {
    let lines = workflows
        .iter()
        .filter(|w| filter.matches(w))
        .map(|w| {
            format!(
                "{} [{}] | {} / {} / {} | {} | versions: {}",
                w.name,
                if w.valid { "valid" } else { "invalid" },
                w.scope,
                w.provenance,
                w.activation,
                w.digest,
                w.versions.join(", ")
            )
        })
        .collect::<Vec<_>>()
        .join("\n");
    frame.render_widget(
        Paragraph::new(lines)
            .wrap(Wrap { trim: false })
            .block(Block::default().borders(Borders::ALL).title("Workflows")),
        area,
    );
}

/// A diff produced by the host for two workflow versions.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Diff {
    pub workflow_id: String,
    pub from: String,
    pub to: String,
    pub text: String,
}

/// Render host-supplied diff text without interpreting or recomputing it.
pub fn render_diff(frame: &mut Frame<'_>, area: Rect, diff: &Diff, scroll: u16) {
    let title = format!("{}: {} → {}", diff.workflow_id, diff.from, diff.to);
    frame.render_widget(
        Paragraph::new(diff.text.as_str())
            .scroll((scroll, 0))
            .wrap(Wrap { trim: false })
            .block(Block::default().borders(Borders::ALL).title(title)),
        area,
    );
}
