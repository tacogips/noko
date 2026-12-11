//! Host snapshots of task hierarchy and knowledge search.
pub use noko_tasks::{KanbanStatus, TaskLease, TaskOrigin};
use ratatui::{
    Frame,
    layout::Rect,
    widgets::{Block, Borders, Paragraph, Wrap},
};
use std::collections::HashSet;
use std::sync::mpsc::{SyncSender, TrySendError};
/// A task, including the host's hierarchical parent and state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Task {
    pub id: String,
    pub parent: Option<String>,
    pub title: String,
    pub status: KanbanStatus,
    pub origin: TaskOrigin,
    pub lease: Option<TaskLease>,
}
impl Default for Task {
    fn default() -> Self {
        Self {
            id: String::new(),
            parent: None,
            title: String::new(),
            status: KanbanStatus::Backlog,
            origin: TaskOrigin::Planned,
            lease: None,
        }
    }
}
/// A search result with host-provided note text.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Note {
    pub id: String,
    pub title: String,
    pub excerpt: String,
    pub body: String,
}
/// Search and task creation requests, applied only by the authoritative host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    Search {
        query: String,
    },
    Promote {
        note_id: String,
    },
    MoveTask {
        task_id: String,
        status: KanbanStatus,
    },
}
/// Queue a request without blocking.
pub fn submit(sender: &SyncSender<Action>, action: Action) -> Result<(), TrySendError<Action>> {
    super::submit(sender, action)
}
/// Render task states, search results and the selected note.
pub fn render(
    frame: &mut Frame<'_>,
    area: Rect,
    tasks: &[Task],
    notes: &[Note],
    selected_note: Option<&str>,
) {
    let mut lines = vec!["Tasks (Kanban / List)".to_owned()];
    for status in KanbanStatus::ORDER {
        let group: Vec<usize> = tasks
            .iter()
            .enumerate()
            .filter_map(|(index, task)| (task.status == status).then_some(index))
            .collect();
        if group.is_empty() {
            continue;
        }
        lines.push(format!("[{status:?}]"));
        let mut visited = HashSet::new();
        // Render roots first, then any cycles that have no root.
        let roots = group
            .iter()
            .copied()
            .filter(|&index| {
                !group.iter().any(|&candidate| {
                    tasks[index].parent.as_deref() == Some(tasks[candidate].id.as_str())
                })
            })
            .chain(group.iter().copied());
        for root in roots {
            let mut stack = vec![(root, 0usize)];
            while let Some((index, depth)) = stack.pop() {
                if !visited.insert(index) {
                    continue;
                }
                let task = &tasks[index];
                lines.push(format!(
                    "{}{} [{:?}] {} | parent: {} | origin: {:?} | lease: {:?}",
                    "  ".repeat(depth),
                    task.id,
                    task.status,
                    task.title,
                    task.parent.as_deref().unwrap_or("-"),
                    task.origin,
                    task.lease
                ));
                for &child in group.iter().rev() {
                    if tasks[child].parent.as_deref() == Some(task.id.as_str())
                        && !visited.contains(&child)
                    {
                        stack.push((child, depth + 1));
                    }
                }
            }
        }
    }
    lines.push("Knowledge search".into());
    lines.extend(
        notes
            .iter()
            .map(|n| format!("{}: {} — {}", n.id, n.title, n.excerpt)),
    );
    if let Some(note) = notes.iter().find(|n| Some(n.id.as_str()) == selected_note) {
        lines.push(format!("Note: {}\n{}", note.title, note.body));
    }
    frame.render_widget(
        Paragraph::new(lines.join("\n"))
            .wrap(Wrap { trim: false })
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .title("Tasks & Knowledge"),
            ),
        area,
    );
}

/// Render host tasks and their authoritative scheduling metadata.
pub fn render_host_tasks(
    frame: &mut Frame<'_>,
    area: Rect,
    tasks: &[noko_app_core::tui_bridge::TaskSnapshot],
) {
    let mut lines = vec!["Tasks (Kanban / List)".to_owned()];
    for status in KanbanStatus::ORDER {
        for task in tasks.iter().filter(|task| task.item.status == status) {
            lines.push(format!(
                "{} [{:?}] {} | parent: {} | origin: {:?} | lease: {:?}",
                task.item.id.0,
                task.item.status,
                task.item.title,
                task.parent
                    .map(|id| id.0.to_string())
                    .unwrap_or_else(|| "-".into()),
                task.origin,
                task.lease
            ));
        }
    }
    frame.render_widget(
        Paragraph::new(lines.join("\n"))
            .wrap(Wrap { trim: false })
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .title("Tasks & Knowledge"),
            ),
        area,
    );
}
