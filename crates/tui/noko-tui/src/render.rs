//! Four-region terminal shell rendering.
use crate::{
    bridge::HostEvent,
    shell::{Shell, VIEWS},
};
use ratatui::{
    Terminal,
    backend::Backend,
    layout::{Constraint, Direction, Layout},
    widgets::{Block, Borders, Clear, Paragraph},
};
use std::io;

pub(crate) fn draw<B: Backend>(
    terminal: &mut Terminal<B>,
    status: &HostEvent,
    shell: &Shell,
) -> io::Result<()> {
    terminal
        .draw(|frame| {
            let area = frame.area();
            let regions = Layout::default()
                .direction(Direction::Vertical)
                .constraints([
                    Constraint::Length(1),
                    Constraint::Min(1),
                    Constraint::Length(2),
                ])
                .split(area);
            let body = Layout::default()
                .direction(Direction::Horizontal)
                .constraints([Constraint::Length(24), Constraint::Min(1)])
                .split(regions[1]);
            let state = match status {
                HostEvent::Connecting => "Connecting".to_owned(),
                HostEvent::Ready => "Connected".to_owned(),
                HostEvent::DroneSnapshot(_) => "Connected".to_owned(),
                HostEvent::Snapshot { unavailable, .. } if !unavailable.is_empty() => {
                    format!("Unavailable (stale): {}", unavailable.join(", "))
                }
                HostEvent::Snapshot { .. } => "Connected".to_owned(),
                HostEvent::ControlResult(Ok(message)) => format!("Control: {message}"),
                HostEvent::ControlResult(Err(error)) => format!("Control failed: {error}"),
                HostEvent::Disconnected(reason) => format!("Disconnected: {reason}"),
            };
            let (bot, topic) = shell.selected_context();
            frame.render_widget(
                Paragraph::new(format!(
                    "noko tui | {state} | Topic: {} | Bot: {} | ACP: - | Needs: -",
                    topic.unwrap_or("-"),
                    bot.unwrap_or("-")
                )),
                regions[0],
            );
            let mut rail = VIEWS
                .iter()
                .enumerate()
                .map(|(i, name)| format!("[{}] {}", i + 1, name))
                .collect::<Vec<_>>();
            rail.push("--- Bots / Topics ---".into());
            rail.extend(shell.rows().into_iter().enumerate().map(|(i, (row, _))| {
                format!("{} {row}", if i == shell.selected { ">" } else { " " })
            }));
            frame.render_widget(
                Paragraph::new(rail.join("\n"))
                    .block(Block::default().borders(Borders::ALL).title("Navigation")),
                body[0],
            );
            match shell.view {
                0 => {
                    let mut chat = shell.chat.clone();
                    if !shell.portal_open {
                        chat.portal = None;
                    }
                    crate::views::bot_chat::render(frame, body[1], &chat);
                }
                1 => match &shell.host_drones {
                    Some(snapshot) => {
                        let mut lines = snapshot
                            .as_array()
                            .map(|drones| {
                                drones
                                    .iter()
                                    .take(100)
                                    .filter_map(|drone| {
                                        Some(format!(
                                            "{}  topic {}  {}",
                                            drone.get("id")?.as_str()?,
                                            drone.get("topic")?.as_str()?,
                                            drone.get("state")?.as_str()?,
                                        ))
                                    })
                                    .collect::<Vec<_>>()
                                    .join("\n")
                            })
                            .unwrap_or_default();
                        if let Some(monitors) = shell.host_monitors.as_ref().and_then(|value| value.as_array()) {
                            lines.push_str("\n\nMonitor authority\n");
                            for monitor in monitors.iter().take(100) {
                                if let (Some(session), Some(epoch), Some(active), Some(interventions), Some(restarts)) = (
                                    monitor.get("session_id").and_then(|v| v.as_str()),
                                    monitor.get("epoch").and_then(|v| v.as_i64()),
                                    monitor.get("active").and_then(|v| v.as_bool()),
                                    monitor.get("intervention_count").and_then(|v| v.as_i64()),
                                    monitor.get("restart_count").and_then(|v| v.as_i64()),
                                ) {
                                    lines.push_str(&format!("{session}  epoch {epoch}  {}  interventions {interventions}  restarts {restarts}\n", if active { "active" } else { "inactive" }));
                                }
                            }
                        }
                        frame.render_widget(
                            Paragraph::new(lines)
                                .block(Block::default().borders(Borders::ALL).title("Host drones")),
                            body[1],
                        );
                    }
                    _ => crate::views::drone_inspector::render(frame, body[1], &shell.inspector),
                },
                2 => crate::views::needs_you::render(frame, body[1], &shell.needs_you),
                3 => match shell.workflows.get(shell.workflow_index).and_then(|workflow| {
                    shell.workflow_diffs.iter().find(|diff| diff.workflow_id == workflow.id)
                }) {
                    Some(diff) => {
                        crate::views::workflows::render_diff(frame, body[1], diff, shell.scroll)
                    }
                    None => crate::views::workflows::render(
                        frame,
                        body[1],
                        &shell.workflows,
                        &Default::default(),
                    ),
                },
                4 => match &shell.host_tasks {
                    Some(tasks) => {
                        crate::views::tasks_knowledge::render_host_tasks(frame, body[1], tasks)
                    }
                    None => crate::views::tasks_knowledge::render(
                        frame,
                        body[1],
                        &shell.tasks,
                        &shell.notes,
                        None,
                    ),
                },
                5 => crate::views::plugins::render_page(
                    frame,
                    body[1],
                    &shell.plugins,
                    &shell.plugin_search,
                    shell.plugin_offset,
                    shell.scroll,
                ),
                6 => crate::views::agents_mesh::render(frame, body[1], &shell.mesh),
                7 => crate::views::settings::render(frame, body[1], &shell.settings),
                _ => {}
            }
            let input = if shell.plugin_search_editing {
                format!("Plugin search: {}", shell.plugin_search)
            } else if shell.view == 5 && !shell.editing {
                format!(
                    "Search: {} | f search | [ ] page | PageUp/PageDown scroll",
                    shell.plugin_search
                )
            } else if shell.editing {
                format!("> {}", shell.input)
            } else {
                "/answer /approve /cancel /handover | Ctrl+K | q quit".into()
            };
            frame.render_widget(
                Paragraph::new(format!(
                    "{input}\n{}",
                    shell.notice.as_deref().unwrap_or("")
                )),
                regions[2],
            );
            if shell.palette {
                let popup = Layout::default()
                    .direction(Direction::Vertical)
                    .constraints([
                        Constraint::Percentage(15),
                        Constraint::Length(10),
                        Constraint::Min(0),
                    ])
                    .split(area)[1];
                let popup = Layout::default()
                    .direction(Direction::Horizontal)
                    .constraints([
                        Constraint::Percentage(20),
                        Constraint::Percentage(60),
                        Constraint::Percentage(20),
                    ])
                    .split(popup)[1];
                frame.render_widget(Clear, popup);
                let options = VIEWS
                    .iter()
                    .enumerate()
                    .map(|(i, name)| format!("[{}] {name}", i + 1))
                    .collect::<Vec<_>>()
                    .join("\n");
                frame.render_widget(
                    Paragraph::new(options).block(
                        Block::default()
                            .borders(Borders::ALL)
                            .title("Command Palette (Esc closes)"),
                    ),
                    popup,
                );
            }
        })
        .map_err(|error| io::Error::other(error.to_string()))?;
    Ok(())
}
