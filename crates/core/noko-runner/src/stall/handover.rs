//! Bounded, redacted context for stalled-session handover.

use std::{collections::BTreeMap, future::Future, pin::Pin, sync::Arc};

use noko_clock::Clock;
use noko_redact::Redactor;
use noko_workflow::model::policy::{StallPolicyError, render_handover_template};
use tokio_util::sync::CancellationToken;

/// Maximum byte length of each redacted handover evidence section.
pub const HANDOVER_EVIDENCE_BYTES: usize = 8192;
/// Maximum number of recent backend events included in a handover.
pub const HANDOVER_EVENT_COUNT: usize = 20;

/// Supplies a workspace summary using the caller's environment and cancellation.
pub trait WorkspaceSummaryProvider: Send + Sync {
    /// Returns no summary when unavailable, cancelled, or timed out.
    fn summarize<'a>(
        &'a self,
        environment: &'a BTreeMap<String, String>,
        clock: &'a dyn Clock,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Option<String>> + Send + 'a>>;
}

/// Host-supplied inputs for redacting and building a handover.
#[derive(Clone, Default)]
pub struct HandoverEnvironment {
    /// Registered secrets scrubbed from evidence and the rendered prompt.
    pub redactor: Redactor,
    /// Environment passed to the workspace summary provider.
    pub environment: BTreeMap<String, String>,
    /// Optional workspace change summary.
    pub workspace_summary: Option<Arc<dyn WorkspaceSummaryProvider>>,
}

/// Context needed to synthesize a stalled attempt's replacement prompt.
pub struct HandoverContext<'a> {
    pub original_prompt: &'a str,
    pub step_id: &'a str,
    pub node_id: &'a str,
    pub consecutive_nudges: u32,
    pub handover_restart_index: u32,
    pub previous_execution_id: &'a str,
    pub recent_events: &'a [String],
    pub streamed_text: &'a str,
    pub workspace_summary: &'a str,
}

/// Returns the longest UTF-8 suffix within the requested byte limit.
#[must_use]
pub fn utf8_tail_within(text: &str, max_bytes: usize) -> &str {
    let mut start = text.len().saturating_sub(max_bytes);
    while !text.is_char_boundary(start) {
        start += 1;
    }
    &text[start..]
}

/// Renders the eight handover fields after secret redaction and evidence bounding.
pub fn build_stall_handover_prompt(
    template: &str,
    context: &HandoverContext<'_>,
    redactor: &Redactor,
) -> Result<String, StallPolicyError> {
    let first = context
        .recent_events
        .len()
        .saturating_sub(HANDOVER_EVENT_COUNT);
    let mut recent = context.recent_events[first..].join("\n");
    if !recent.is_empty() && !context.streamed_text.is_empty() {
        recent.push('\n');
    }
    recent.push_str(context.streamed_text);
    let recent = redactor.redact_str(&recent);
    let workspace = redactor.redact_str(context.workspace_summary);
    let fields = BTreeMap::from([
        (
            "original_prompt".to_owned(),
            redactor.redact_str(context.original_prompt),
        ),
        ("step_id".to_owned(), redactor.redact_str(context.step_id)),
        ("node_id".to_owned(), redactor.redact_str(context.node_id)),
        (
            "consecutive_nudges".to_owned(),
            context.consecutive_nudges.to_string(),
        ),
        (
            "handover_restart_index".to_owned(),
            context.handover_restart_index.to_string(),
        ),
        (
            "previous_execution_id".to_owned(),
            redactor.redact_str(context.previous_execution_id),
        ),
        (
            "recent_events".to_owned(),
            utf8_tail_within(&recent, HANDOVER_EVIDENCE_BYTES).to_owned(),
        ),
        (
            "workspace_summary".to_owned(),
            utf8_tail_within(&workspace, HANDOVER_EVIDENCE_BYTES).to_owned(),
        ),
    ]);
    render_handover_template(template, &fields).map(|rendered| redactor.redact_str(&rendered))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utf8_tail_never_splits_a_character() {
        let text = "漢".repeat(4000);
        let tail = utf8_tail_within(&text, HANDOVER_EVIDENCE_BYTES);
        assert!(tail.len() <= HANDOVER_EVIDENCE_BYTES);
        assert!(tail.chars().all(|ch| ch == '漢'));
        assert_eq!(utf8_tail_within("é", 1), "");
    }

    #[test]
    fn prompt_bounds_redacts_and_selects_recent_events() {
        let events: Vec<String> = (0..25).map(|index| format!("event-{index}")).collect();
        let partial = format!("{} secret-value", "漢".repeat(4000));
        let mut redactor = Redactor::new();
        redactor.register_secret("secret-value");
        let context = HandoverContext {
            original_prompt: "secret-value objective",
            step_id: "step",
            node_id: "node",
            consecutive_nudges: 2,
            handover_restart_index: 1,
            previous_execution_id: "old",
            recent_events: &events,
            streamed_text: &partial,
            workspace_summary: &partial,
        };
        let rendered = build_stall_handover_prompt(
            "{{originalPrompt}}|{{recentEvents}}|{{workspaceSummary}}",
            &context,
            &redactor,
        );
        assert!(rendered.is_ok());
        let Ok(rendered) = rendered else { return };
        assert!(!rendered.contains("secret-value"));
        assert!(rendered.contains("[REDACTED]"));
        let fields: Vec<&str> = rendered.split('|').collect();
        assert_eq!(fields.len(), 3);
        assert!(fields[1].len() <= HANDOVER_EVIDENCE_BYTES);
        assert!(fields[2].len() <= HANDOVER_EVIDENCE_BYTES);

        let context = HandoverContext {
            streamed_text: "",
            ..context
        };
        let rendered = build_stall_handover_prompt("{{recent_events}}", &context, &redactor);
        assert!(rendered.is_ok());
        let Ok(rendered) = rendered else { return };
        assert!(!rendered.contains("event-4\n"));
        assert!(rendered.starts_with("event-5\n"));
        assert!(rendered.ends_with("event-24"));
    }
}
