//! Deterministic handover brief rendering.
use super::model::BRIEF_MAX_BYTES;

/// Redacted content used to construct a handover brief.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BriefInput {
    pub title: String,
    pub instruction: String,
    pub progress: Vec<String>,
    pub remaining_steps: Vec<String>,
}

/// Render an ordered Markdown brief. Callers must redact input before rendering.
pub fn render_brief(input: &BriefInput) -> Result<String, BriefTooLarge> {
    let mut brief = format!("# {}\n\n{}\n", input.title, input.instruction);
    if !input.progress.is_empty() {
        brief.push_str("\n## Progress\n");
        for item in &input.progress {
            brief.push_str("- ");
            brief.push_str(item);
            brief.push('\n');
        }
    }
    if !input.remaining_steps.is_empty() {
        brief.push_str("\n## Remaining steps\n");
        for step in &input.remaining_steps {
            brief.push_str("- ");
            brief.push_str(step);
            brief.push('\n');
        }
    }
    if brief.len() > BRIEF_MAX_BYTES {
        return Err(BriefTooLarge { size: brief.len() });
    }
    Ok(brief)
}

/// The rendered brief exceeds its encoded size limit.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("handover brief exceeds size limit: {size} bytes")]
pub struct BriefTooLarge {
    pub size: usize,
}
