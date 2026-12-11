//! Single MainBot conversation timeline (D38) with inline DroneOutputRef cards.
use ratatui::{
    Frame,
    layout::Rect,
    widgets::{Block, Borders, Paragraph, Wrap},
};

/// A host-provided conversation item. Drone output is represented by a reference,
/// never copied into the bot's conversation history.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChatEntry {
    Message { speaker: String, text: String },
    DroneOutput { id: u64, summary: String },
}

/// Snapshot of the chat view.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BotChat {
    pub entries: Vec<ChatEntry>,
}

/// Render the conversation timeline.
pub fn render(frame: &mut Frame<'_>, area: Rect, chat: &BotChat) {
    let lines = chat
        .entries
        .iter()
        .map(|entry| match entry {
            ChatEntry::Message { speaker, text } => format!("{speaker}: {text}"),
            ChatEntry::DroneOutput { id, summary } => format!("[DroneOutputRef #{id}] {summary}"),
        })
        .collect::<Vec<_>>()
        .join("\n");
    let lines = if lines.is_empty() {
        "No data available".to_owned()
    } else {
        lines
    };
    frame.render_widget(
        Paragraph::new(lines)
            .wrap(Wrap { trim: false })
            .block(Block::default().borders(Borders::ALL).title("Bot Chat")),
        area,
    );
}
