//! Host snapshots and runner-authoritative drone controls.
use ratatui::{
    Frame,
    layout::Rect,
    widgets::{Block, Borders, Paragraph, Wrap},
};
use std::sync::mpsc::{SyncSender, TrySendError};

/// One step and its dependency edges in the live workflow DAG.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Step {
    pub id: u64,
    pub label: String,
    pub status: String,
    pub depends_on: Vec<u64>,
    /// Current runner attempt; controls must include this guard.
    pub attempt_id: u64,
    /// Actions the host currently permits for this attempt.
    pub allowed_actions: Vec<ManualAction>,
}

/// Text produced by the configured secret scrubber for display.
///
/// The host must register all applicable secrets with the redactor before
/// constructing a value. The private field prevents accidental raw strings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RedactedText(String);

impl RedactedText {
    /// Scrub text before it reaches a view.
    #[must_use]
    pub fn scrub(redactor: &noko_redact::Redactor, input: &str) -> Self {
        Self(redactor.redact_str(input))
    }

    /// Access the scrubbed text for rendering.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Snapshot of runner state with scrubbed activity output.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DroneInspector {
    pub drone_id: u64,
    pub steps: Vec<Step>,
    pub redacted_tail: Vec<RedactedText>,
    pub watchdog: String,
    pub monitor: String,
}

impl DroneInspector {
    /// Build a guarded request only when the host snapshot permits the action.
    #[must_use]
    pub fn control(&self, step_id: u64, action: ManualAction) -> Option<ManualControl> {
        let step = self.steps.iter().find(|step| step.id == step_id)?;
        step.allowed_actions
            .contains(&action)
            .then_some(ManualControl {
                drone_id: self.drone_id,
                step_id,
                attempt_id: step.attempt_id,
                action,
            })
    }
}

/// A request only; the runner validates current attempt and transition guards.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ManualAction {
    Nudge,
    HandoverRestart,
    Cancel,
}

/// Guard information is passed to the runner with every request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ManualControl {
    pub drone_id: u64,
    pub step_id: u64,
    pub attempt_id: u64,
    pub action: ManualAction,
}

/// Submit without blocking the render thread. Success means queued, not applied.
pub fn submit_control(
    sender: &SyncSender<ManualControl>,
    request: ManualControl,
) -> Result<(), TrySendError<ManualControl>> {
    super::submit(sender, request)
}

/// Render the DAG, redacted tail and supervision state.
pub fn render(frame: &mut Frame<'_>, area: Rect, inspector: &DroneInspector) {
    let mut lines = vec![
        format!("Drone #{}", inspector.drone_id),
        "Workflow DAG:".into(),
    ];
    lines.extend(inspector.steps.iter().map(|step| {
        format!(
            "#{} {} [{}] <- {:?}",
            step.id, step.label, step.status, step.depends_on
        )
    }));
    for step in &inspector.steps {
        lines.push(format!(
            "#{} attempt {} controls: {}",
            step.id,
            step.attempt_id,
            [
                ManualAction::Nudge,
                ManualAction::HandoverRestart,
                ManualAction::Cancel
            ]
            .iter()
            .map(|action| format!(
                "{:?}{}",
                action,
                if step.allowed_actions.contains(action) {
                    ""
                } else {
                    " (disabled)"
                }
            ))
            .collect::<Vec<_>>()
            .join(", ")
        ));
    }
    lines.push(format!("D18 watchdog: {}", inspector.watchdog));
    lines.push(format!("D27 monitor: {}", inspector.monitor));
    lines.push("Redacted activity:".into());
    lines.extend(
        inspector
            .redacted_tail
            .iter()
            .map(|text| text.as_str().to_owned()),
    );
    frame.render_widget(
        Paragraph::new(lines.join("\n"))
            .wrap(Wrap { trim: false })
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .title("Drone Inspector"),
            ),
        area,
    );
}

#[cfg(test)]
mod tests {
    use super::RedactedText;

    #[test]
    fn activity_text_is_scrubbed_before_rendering() {
        let mut redactor = noko_redact::Redactor::new();
        redactor.register_secret("synthetic-secret");
        let text = RedactedText::scrub(&redactor, "token=synthetic-secret");
        assert_eq!(text.as_str(), "token=[REDACTED]");
    }
}
