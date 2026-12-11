//! Conversation timeline and research portal.
use ratatui::{
    Frame,
    layout::{Constraint, Direction, Layout, Rect},
    widgets::{Block, Borders, Paragraph, Wrap},
};

/// A host-provided conversation item. Drone output is represented by a reference,
/// never copied into the bot's conversation history.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChatEntry {
    Message { speaker: String, text: String },
    DroneOutput { id: u64, summary: String },
    ResearchThread { id: u64, summary: String },
}

/// KnowledgeBot thread opened independently of the MainBot timeline.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResearchPortal {
    pub thread_id: u64,
    pub messages: Vec<String>,
}

/// Snapshot of the chat view.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BotChat {
    pub entries: Vec<ChatEntry>,
    pub portal: Option<ResearchPortal>,
}

/// Render a chat and, when open, its independent research pane.
pub fn render(frame: &mut Frame<'_>, area: Rect, chat: &BotChat) {
    let areas = if chat.portal.is_some() && area.width >= 60 {
        Layout::default()
            .direction(Direction::Horizontal)
            .constraints([Constraint::Percentage(50), Constraint::Percentage(50)])
            .split(area)
            .to_vec()
    } else {
        vec![area]
    };
    let lines = chat
        .entries
        .iter()
        .map(|entry| match entry {
            ChatEntry::Message { speaker, text } => format!("{speaker}: {text}"),
            ChatEntry::DroneOutput { id, summary } => format!("[DroneOutputRef #{id}] {summary}"),
            ChatEntry::ResearchThread { id, summary } => {
                format!("[ResearchThreadRef #{id}] {summary} (p: portal)")
            }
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
        areas[0],
    );
    if let Some(portal) = &chat.portal
        && areas.len() > 1
    {
        frame.render_widget(
            Paragraph::new(portal.messages.join("\n"))
                .wrap(Wrap { trim: false })
                .block(
                    Block::default()
                        .borders(Borders::ALL)
                        .title(format!("KnowledgeBot #{}", portal.thread_id)),
                ),
            areas[1],
        );
    }
}
