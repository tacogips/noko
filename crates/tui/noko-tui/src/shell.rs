//! Shell state and typed deterministic control requests.
use crate::views::{bot_chat::BotChat, drone_inspector::DroneInspector, needs_you::NeedsYouQueue};
use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use std::sync::mpsc;

/// Urgent operator request, delivered independently of the LLM turn queue.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ControlCommand {
    /// Resolve a question for a drone.
    Answer {
        drone: u64,
        request: u64,
        option: u64,
    },
    /// Answer using production host identifiers.
    AnswerById {
        drone_id: String,
        request_id: String,
        option: String,
    },
    /// Approve a launch proposal.
    Approve { proposal: u64 },
    /// Approve using a production host identifier.
    ApproveById { proposal_id: String },
    /// Cancel a drone.
    Cancel { drone: u64 },
    /// Cancel a production drone identified by UUID.
    CancelById { drone_id: String },
    /// Trigger a drone handover.
    Handover { drone: u64 },
    /// Submit a typed request to the authoritative host.
    Host(crate::bridge::HostCommand),
}

/// Parse the deterministic control bar's explicit numeric identifiers.
pub fn parse_control(input: &str) -> Result<ControlCommand, &'static str> {
    let parts: Vec<_> = input.split_whitespace().collect();
    let number = |s: &str| s.parse().map_err(|_| "IDs must be unsigned integers");
    match parts.as_slice() {
        ["/handoff", thread_ref, target] => {
            Ok(ControlCommand::Host(crate::bridge::HostCommand::Handoff {
                thread_ref: (*thread_ref).into(),
                target: (*target).into(),
            }))
        }
        [
            action @ ("/intervene" | "/drain" | "/handover-session" | "/restart"),
            session,
            epoch,
        ] => {
            let action = match *action {
                "/intervene" => crate::bridge::ManualAction::Intervene,
                "/drain" => crate::bridge::ManualAction::CancelAndDrain,
                "/handover-session" => crate::bridge::ManualAction::Handover,
                _ => crate::bridge::ManualAction::Restart,
            };
            Ok(ControlCommand::Host(
                crate::bridge::HostCommand::ManualControl(crate::bridge::ManualControl {
                    session_id: (*session).into(),
                    epoch: number(epoch)?,
                    action,
                }),
            ))
        }
        ["/task-move", task, status, revision] => {
            let status = serde_json::from_value(serde_json::Value::String((*status).into()))
                .map_err(|_| "invalid task status")?;
            Ok(ControlCommand::Host(crate::bridge::HostCommand::Task(
                crate::bridge::TaskRequest::Move {
                    task_id: (*task).into(),
                    status,
                    revision: number(revision)?,
                },
            )))
        }
        ["/task-cancel", task, revision] => Ok(ControlCommand::Host(
            crate::bridge::HostCommand::Task(crate::bridge::TaskRequest::Cancel {
                task_id: (*task).into(),
                revision: number(revision)?,
            }),
        )),
        ["/task-approve", task, digest, zones @ ..] => Ok(ControlCommand::Host(
            crate::bridge::HostCommand::Task(crate::bridge::TaskRequest::Approve {
                task_id: (*task).into(),
                zones: zones.iter().map(|zone| (*zone).to_owned()).collect(),
                approval_digest: (*digest).into(),
            }),
        )),
        ["/task-claim", topic, drone, origin] => {
            let origin = serde_json::from_str(origin).map_err(|_| "invalid task origin JSON")?;
            Ok(ControlCommand::Host(crate::bridge::HostCommand::Task(
                crate::bridge::TaskRequest::Claim {
                    topic_id: (*topic).into(),
                    drone_id: (*drone).into(),
                    origin,
                },
            )))
        }
        ["/profile", profile] => Ok(ControlCommand::Host(crate::bridge::HostCommand::Settings(
            crate::bridge::SettingsRequest::SelectProfile {
                profile: (*profile).into(),
            },
        ))),
        ["/monitor-interval", interval] => {
            Ok(ControlCommand::Host(crate::bridge::HostCommand::Settings(
                crate::bridge::SettingsRequest::SetMonitorInterval {
                    interval: (*interval).into(),
                },
            )))
        }
        ["/answer", drone, request, option] if valid_uuid_shape(drone) => {
            Ok(ControlCommand::AnswerById {
                drone_id: (*drone).into(),
                request_id: (*request).into(),
                option: (*option).into(),
            })
        }
        ["/answer", drone, request, option] => Ok(ControlCommand::Answer {
            drone: number(drone)?,
            request: number(request)?,
            option: number(option)?,
        }),
        ["/approve", proposal] if valid_uuid_shape(proposal) => Ok(ControlCommand::ApproveById {
            proposal_id: (*proposal).into(),
        }),
        ["/approve", proposal] => Ok(ControlCommand::Approve {
            proposal: number(proposal)?,
        }),
        ["/cancel", drone] => match number(drone) {
            Ok(drone) => Ok(ControlCommand::Cancel { drone }),
            Err(_) if valid_uuid_shape(drone) => Ok(ControlCommand::CancelById {
                drone_id: (*drone).to_owned(),
            }),
            Err(error) => Err(error),
        },
        ["/handover", drone] => Ok(ControlCommand::Handover {
            drone: number(drone)?,
        }),
        _ => Err(
            "Use /answer <drone> <request> <option>, /approve <proposal>, /cancel <drone>, or /handover <drone>",
        ),
    }
}

fn valid_uuid_shape(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(index, byte)| {
            if [8, 13, 18, 23].contains(&index) {
                byte == b'-'
            } else {
                byte.is_ascii_hexdigit()
            }
        })
}

/// A topic and its drones for display in the navigation rail.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Topic {
    pub name: String,
    pub drones: Vec<String>,
    pub expanded: bool,
}

/// A bot and its topics for display in the navigation rail.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Bot {
    pub name: String,
    pub topics: Vec<Topic>,
    pub expanded: bool,
}

/// Eight shell destinations; content is supplied by subsequent views.
pub const VIEWS: [&str; 8] = [
    "Bot Chat",
    "Drones & D18/D27",
    "NeedsYou",
    "Workflows",
    "Tasks & Knowledge",
    "Plugins",
    "ACP & Mesh",
    "Settings",
];

#[derive(Clone, Default)]
pub(crate) struct Shell {
    pub bots: Vec<Bot>,
    pub selected: usize,
    pub view: usize,
    pub palette: bool,
    pub editing: bool,
    pub input: String,
    pub notice: Option<String>,
    pub control: Option<mpsc::SyncSender<ControlCommand>>,
    pub host_control: Option<tokio::sync::mpsc::Sender<crate::bridge::HostCommand>>,
    pub chat: BotChat,
    pub inspector: DroneInspector,
    pub needs_you: NeedsYouQueue,
    pub portal_open: bool,
    pub workflows: Vec<crate::views::workflows::Workflow>,
    pub workflow_diffs: Vec<crate::views::workflows::Diff>,
    pub workflow_index: usize,
    pub tasks: Vec<crate::views::tasks_knowledge::Task>,
    pub host_tasks: Option<Vec<noko_app_core::tui_bridge::TaskSnapshot>>,
    pub host_drones: Option<serde_json::Value>,
    pub host_monitors: Option<serde_json::Value>,
    pub notes: Vec<crate::views::tasks_knowledge::Note>,
    pub plugins: Vec<crate::views::plugins::Plugin>,
    pub mesh: crate::views::agents_mesh::Snapshot,
    pub settings: crate::views::settings::Snapshot,
    pub scroll: u16,
    pub plugin_search: String,
    pub plugin_search_editing: bool,
    pub plugin_offset: usize,
}

type RailRow = (String, Option<(usize, Option<usize>)>);

impl Shell {
    pub fn selected_context(&self) -> (Option<&str>, Option<&str>) {
        let mut index = 0;
        for bot in &self.bots {
            if index == self.selected {
                return (Some(&bot.name), None);
            }
            index += 1;
            if bot.expanded {
                for topic in &bot.topics {
                    if index == self.selected {
                        return (Some(&bot.name), Some(&topic.name));
                    }
                    index += 1;
                    if topic.expanded {
                        if self.selected < index + topic.drones.len() {
                            return (Some(&bot.name), Some(&topic.name));
                        }
                        index += topic.drones.len();
                    }
                }
            }
        }
        (None, None)
    }

    pub fn rows(&self) -> Vec<RailRow> {
        let mut rows = Vec::new();
        for (b, bot) in self.bots.iter().enumerate() {
            rows.push((
                format!("{} {}", if bot.expanded { "v" } else { ">" }, bot.name),
                Some((b, None)),
            ));
            if bot.expanded {
                for (t, topic) in bot.topics.iter().enumerate() {
                    rows.push((
                        format!(
                            "  {} {}",
                            if topic.expanded { "v" } else { ">" },
                            topic.name
                        ),
                        Some((b, Some(t))),
                    ));
                    if topic.expanded {
                        rows.extend(
                            topic
                                .drones
                                .iter()
                                .map(|drone| (format!("    {drone}"), None)),
                        );
                    }
                }
            }
        }
        rows
    }

    pub fn key(&mut self, key: KeyEvent) -> bool {
        if key.modifiers.contains(KeyModifiers::CONTROL) && key.code == KeyCode::Char('k') {
            self.palette = !self.palette;
            self.editing = false;
            self.input.clear();
            return true;
        }
        if self.palette {
            match key.code {
                KeyCode::Esc => self.palette = false,
                KeyCode::Char(c @ '1'..='8') => {
                    self.view = c as usize - '1' as usize;
                    self.palette = false;
                }
                _ => {}
            }
            return true;
        }
        if self.plugin_search_editing {
            match key.code {
                KeyCode::Esc | KeyCode::Enter => self.plugin_search_editing = false,
                KeyCode::Backspace => {
                    self.plugin_search.pop();
                    self.plugin_offset = 0;
                    self.scroll = 0;
                }
                KeyCode::Char(c)
                    if !key
                        .modifiers
                        .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT) =>
                {
                    self.plugin_search.push(c);
                    self.plugin_offset = 0;
                    self.scroll = 0;
                }
                _ => {}
            }
            return true;
        }
        if self.editing {
            match key.code {
                KeyCode::Esc => {
                    self.editing = false;
                    self.input.clear();
                }
                KeyCode::Enter => {
                    self.notice = Some(match parse_control(&self.input) {
                        Ok(command) => match &self.control {
                            Some(tx) => match tx.try_send(command) {
                                Ok(()) => "Control submitted".into(),
                                Err(error) => format!("Control failed: {error}"),
                            },
                            None => match (&self.host_control, command) {
                                (Some(sender), command) => {
                                    let command = match command {
                                        ControlCommand::Host(request) => Some(request),
                                        ControlCommand::CancelById { drone_id } => {
                                            Some(crate::bridge::HostCommand::CancelDrone {
                                                drone_id,
                                            })
                                        }
                                        ControlCommand::AnswerById {
                                            drone_id,
                                            request_id,
                                            option,
                                        } => Some(crate::bridge::HostCommand::Answer {
                                            drone_id,
                                            request_id,
                                            option,
                                        }),
                                        ControlCommand::ApproveById { proposal_id } => {
                                            Some(crate::bridge::HostCommand::Approve {
                                                proposal_id,
                                                decision: "approve".into(),
                                            })
                                        }
                                        _ => None,
                                    };
                                    match command.map(|command| sender.try_send(command)) {
                                        None => "Control unavailable: host operation or identifier unsupported".into(),
                                        Some(Ok(())) => "Control queued; awaiting host".into(),
                                        Some(Err(error)) => format!("Control failed: {error}"),
                                    }
                                }
                                (None, _) => "Control unavailable: host is not connected".into(),
                            },
                        },
                        Err(error) => error.into(),
                    });
                    self.input.clear();
                    self.editing = false;
                }
                KeyCode::Backspace => {
                    self.input.pop();
                }
                KeyCode::Char(c)
                    if !key
                        .modifiers
                        .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT) =>
                {
                    self.input.push(c)
                }
                _ => {}
            }
            return true;
        }
        match key.code {
            KeyCode::Char('/') => {
                self.editing = true;
                self.input.push('/');
            }
            KeyCode::Char(c @ '1'..='8') => self.view = c as usize - '1' as usize,
            KeyCode::Char('p') if self.view == 0 => self.portal_open ^= true,
            KeyCode::Char('[') if self.view == 3 => {
                self.workflow_index = self.workflow_index.saturating_sub(1);
                self.scroll = 0;
            }
            KeyCode::Char(']') if self.view == 3 => {
                self.workflow_index =
                    (self.workflow_index + 1).min(self.workflows.len().saturating_sub(1));
                self.scroll = 0;
            }
            KeyCode::Char('f') if self.view == 5 => self.plugin_search_editing = true,
            KeyCode::Char(']') if self.view == 5 => {
                let query = self.plugin_search.to_lowercase();
                let matches = self
                    .plugins
                    .iter()
                    .filter(|plugin| {
                        plugin.id.to_lowercase().contains(&query)
                            || plugin.name.to_lowercase().contains(&query)
                    })
                    .count();
                let next = self
                    .plugin_offset
                    .saturating_add(crate::views::plugins::SEARCH_LIMIT);
                if next < matches {
                    self.plugin_offset = next;
                    self.scroll = 0;
                }
            }
            KeyCode::Char('[') if self.view == 5 => {
                self.plugin_offset = self
                    .plugin_offset
                    .saturating_sub(crate::views::plugins::SEARCH_LIMIT);
                self.scroll = 0;
            }
            KeyCode::PageUp => self.scroll = self.scroll.saturating_sub(1),
            KeyCode::PageDown => self.scroll = self.scroll.saturating_add(1),
            KeyCode::Up => self.selected = self.selected.saturating_sub(1),
            KeyCode::Down => {
                self.selected = (self.selected + 1).min(self.rows().len().saturating_sub(1))
            }
            KeyCode::Enter | KeyCode::Char(' ') => {
                if let Some((_, Some((b, topic)))) = self.rows().get(self.selected) {
                    if let Some(t) = topic {
                        self.bots[*b].topics[*t].expanded ^= true;
                    } else {
                        self.bots[*b].expanded ^= true;
                    }
                }
                self.selected = self.selected.min(self.rows().len().saturating_sub(1));
            }
            _ => return false,
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn enter_command(shell: &mut Shell, command: &str) {
        shell.editing = true;
        shell.input = command.into();
        shell.key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
    }

    #[test]
    fn palette_clears_abandoned_control_input() {
        let mut shell = Shell {
            editing: true,
            input: "/cancel 1".into(),
            ..Shell::default()
        };
        shell.key(KeyEvent::new(KeyCode::Char('k'), KeyModifiers::CONTROL));
        assert!(shell.input.is_empty());
        assert!(shell.palette);
    }

    #[test]
    fn control_reports_unavailable_full_and_invalid_ids() {
        let mut shell = Shell::default();
        enter_command(&mut shell, "/cancel 1");
        assert!(
            shell
                .notice
                .as_deref()
                .unwrap()
                .contains("Control unavailable")
        );
        let (tx, _rx) = mpsc::sync_channel(1);
        tx.try_send(ControlCommand::Cancel { drone: 2 }).unwrap();
        shell.control = Some(tx);
        enter_command(&mut shell, "/cancel 1");
        assert!(shell.notice.as_deref().unwrap().contains("Control failed"));
        enter_command(&mut shell, "/cancel nope");
        assert_eq!(
            shell.notice.as_deref(),
            Some("IDs must be unsigned integers")
        );
    }

    #[test]
    fn production_controls_preserve_host_identifiers() {
        let (sender, mut receiver) = tokio::sync::mpsc::channel(2);
        let mut shell = Shell {
            host_control: Some(sender),
            ..Shell::default()
        };
        let id = "018f0000-0000-7000-8000-000000000001";
        enter_command(&mut shell, &format!("/answer {id} request-1 yes"));
        assert_eq!(
            receiver.try_recv().unwrap(),
            crate::bridge::HostCommand::Answer {
                drone_id: id.into(),
                request_id: "request-1".into(),
                option: "yes".into(),
            }
        );
        enter_command(&mut shell, &format!("/approve {id}"));
        assert_eq!(
            receiver.try_recv().unwrap(),
            crate::bridge::HostCommand::Approve {
                proposal_id: id.into(),
                decision: "approve".into(),
            }
        );
    }

    #[test]
    fn manual_requests_retain_session_epoch_and_action() {
        for (command, action) in [
            (
                "/intervene session 7",
                crate::bridge::ManualAction::Intervene,
            ),
            (
                "/drain session 7",
                crate::bridge::ManualAction::CancelAndDrain,
            ),
            (
                "/handover-session session 7",
                crate::bridge::ManualAction::Handover,
            ),
            ("/restart session 7", crate::bridge::ManualAction::Restart),
        ] {
            assert_eq!(
                parse_control(command).unwrap(),
                ControlCommand::Host(crate::bridge::HostCommand::ManualControl(
                    crate::bridge::ManualControl {
                        session_id: "session".into(),
                        epoch: 7,
                        action
                    }
                ))
            );
        }
    }

    #[test]
    fn task_approval_preserves_conflict_zones() {
        assert_eq!(
            parse_control("/task-approve task-1 digest src/api src/ui").unwrap(),
            ControlCommand::Host(crate::bridge::HostCommand::Task(
                crate::bridge::TaskRequest::Approve {
                    task_id: "task-1".into(),
                    zones: vec!["src/api".into(), "src/ui".into()],
                    approval_digest: "digest".into(),
                }
            ))
        );
    }

    #[test]
    fn handoff_command_contains_only_the_reference_and_target() {
        assert_eq!(
            parse_control("/handoff thread-1 codex").unwrap(),
            ControlCommand::Host(crate::bridge::HostCommand::Handoff {
                thread_ref: "thread-1".into(),
                target: "codex".into(),
            })
        );
        assert!(parse_control("/handoff thread-1 codex client-text").is_err());
    }

    #[test]
    fn plugin_search_and_paging_follow_filtered_results() {
        let mut shell = Shell {
            view: 5,
            plugins: (0..=crate::views::plugins::SEARCH_LIMIT)
                .map(|n| crate::views::plugins::Plugin {
                    name: format!("match {n}"),
                    ..Default::default()
                })
                .collect(),
            ..Shell::default()
        };
        shell.key(KeyEvent::new(KeyCode::Char('f'), KeyModifiers::NONE));
        for c in "match".chars() {
            shell.key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE));
        }
        shell.key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
        shell.key(KeyEvent::new(KeyCode::Char(']'), KeyModifiers::NONE));
        assert_eq!(shell.plugin_offset, crate::views::plugins::SEARCH_LIMIT);
        shell.key(KeyEvent::new(KeyCode::Char(']'), KeyModifiers::NONE));
        assert_eq!(shell.plugin_offset, crate::views::plugins::SEARCH_LIMIT);
        shell.key(KeyEvent::new(KeyCode::Char('['), KeyModifiers::NONE));
        assert_eq!(shell.plugin_offset, 0);
        shell.key(KeyEvent::new(KeyCode::PageDown, KeyModifiers::NONE));
        assert_eq!(shell.scroll, 1);
    }

    #[test]
    fn selected_context_tracks_the_rail_hierarchy() {
        let mut shell = Shell {
            bots: vec![Bot {
                name: "bot".into(),
                expanded: true,
                topics: vec![Topic {
                    name: "topic".into(),
                    expanded: true,
                    drones: vec!["drone".into()],
                }],
            }],
            ..Shell::default()
        };
        assert_eq!(shell.selected_context(), (Some("bot"), None));
        shell.selected = 2;
        assert_eq!(shell.selected_context(), (Some("bot"), Some("topic")));
        shell.selected = 5;
        shell.key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
        assert_eq!(shell.selected, 2);
    }
}
