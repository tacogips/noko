//! Bounded, nonblocking UI side of the host communication boundary.
use tokio::sync::{mpsc, watch};

/// Maximum number of pending commands accepted by the host.
pub const COMMAND_CAPACITY: usize = 256;

/// A plugin operation requested by the UI and authorized by the host.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum PluginRequest {
    Install { id: String },
    Link { path: String },
    Enable { id: String },
    Disable { id: String },
    RunPinned { id: String, action: String },
}

/// Manual workflow control, validated and executed by the serve host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum ManualAction {
    Intervene,
    CancelAndDrain,
    Handover,
    Restart,
}

/// A guarded request against a host-owned monitor epoch.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct ManualControl {
    pub session_id: String,
    pub epoch: u64,
    pub action: ManualAction,
}

/// Task changes are requests; the host enforces current state and authorization.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum TaskRequest {
    Move {
        task_id: String,
        status: noko_tasks::KanbanStatus,
        revision: u64,
    },
    Approve {
        task_id: String,
        zones: Vec<String>,
        approval_digest: String,
    },
    Claim {
        topic_id: String,
        drone_id: String,
        origin: noko_tasks::TaskOrigin,
    },
    Cancel {
        task_id: String,
        revision: u64,
    },
}

/// Requested host settings changes.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum SettingsRequest {
    SelectProfile { profile: String },
    SetMonitorInterval { interval: String },
}

/// Requests currently supported by the scaffold host interface.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HostCommand {
    /// Request a fresh host snapshot.
    Refresh,
    /// Request cancellation of a host-owned drone, identified by its UUID.
    CancelDrone { drone_id: String },
    /// Answer an escalation using host-issued identifiers and option ID.
    Answer {
        drone_id: String,
        request_id: String,
        option: String,
    },
    /// Resolve a proposal using its host-issued identifier.
    Approve {
        proposal_id: String,
        decision: String,
    },
    /// Request a guarded manual workflow control.
    ManualControl(ManualControl),
    /// Request a host-authorized task operation.
    Task(TaskRequest),
    /// Request a host-authorized settings change.
    Settings(SettingsRequest),
    /// Request a host-authorized plugin operation.
    Plugin(PluginRequest),
    /// Request a sandbox ceiling; the host must decide whether to accept it.
    SetSandboxCeiling(crate::sandbox_policy::SandboxPluginBinaryPolicy),
    /// Request a host-owned thread handoff without supplying conversation content.
    Handoff { thread_ref: String, target: String },
}

/// A task and its authoritative scheduling metadata.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct TaskSnapshot {
    pub item: noko_tasks::WorkItem,
    pub parent: Option<noko_tasks::WorkItemId>,
    pub origin: Option<noko_tasks::TaskOrigin>,
    pub lease: Option<noko_tasks::TaskLease>,
}

/// Latest host state, coalesced by the watch channel.
#[derive(Debug, Clone, PartialEq, Eq)]
// gpui enables serde_json/preserve_order under workspace feature unification,
// which enlarges `Value`; the variant sizes are not a hot-path concern.
#[allow(clippy::large_enum_variant)]
pub enum HostEvent {
    /// No host snapshot has yet been received.
    Connecting,
    /// The host is ready to receive commands.
    Ready,
    /// The latest drone records returned by the authenticated serve host.
    DroneSnapshot(serde_json::Value),
    /// A coalesced host snapshot, preserving tasks and drones together.
    Snapshot {
        drones: serde_json::Value,
        tasks: Vec<TaskSnapshot>,
        /// Validated workflow catalog entries supplied by the host.
        workflows: serde_json::Value,
        /// Durable monitor authority for the configured session store.
        monitors: serde_json::Value,
        /// Host plugin catalog, or null when unavailable.
        plugins: serde_json::Value,
        /// Host settings, or null when unavailable.
        settings: serde_json::Value,
        /// Snapshot operations that failed or returned invalid data.
        unavailable: Vec<String>,
    },
    /// Result of a request processed by the host.
    ControlResult(Result<String, String>),
    /// A host connection failed or was closed.
    Disconnected(String),
}

/// UI-owned endpoints. Sending is always nonblocking.
pub struct UiBridge {
    commands: mpsc::Sender<HostCommand>,
    events: watch::Receiver<HostEvent>,
}

/// Host-owned endpoints, to be driven on the host runtime.
pub struct HostBridge {
    pub commands: mpsc::Receiver<HostCommand>,
    pub events: watch::Sender<HostEvent>,
}

/// Create a bounded command queue and latest-value event stream.
#[must_use]
pub fn channel() -> (UiBridge, HostBridge) {
    let (commands, host_commands) = mpsc::channel(COMMAND_CAPACITY);
    let (events, ui_events) = watch::channel(HostEvent::Connecting);
    (
        UiBridge {
            commands,
            events: ui_events,
        },
        HostBridge {
            commands: host_commands,
            events,
        },
    )
}

impl UiBridge {
    /// Clone the bounded sender for nonblocking UI control submission.
    #[must_use]
    pub fn command_sender(&self) -> mpsc::Sender<HostCommand> {
        self.commands.clone()
    }
    /// Submit without waiting; full and disconnected queues are reported to the caller.
    pub fn try_send(
        &self,
        command: HostCommand,
    ) -> Result<(), mpsc::error::TrySendError<HostCommand>> {
        self.commands.try_send(command)
    }

    /// Report whether the host published a value that `latest` has not returned yet.
    ///
    /// A closed host channel conservatively reports `true`, because an unseen
    /// final value cannot be distinguished from a seen one.
    #[must_use]
    pub fn has_changed(&self) -> bool {
        self.events.has_changed().unwrap_or(true)
    }

    /// Return the latest event, collapsing any intermediate updates.
    pub fn latest(&mut self) -> HostEvent {
        self.events.borrow_and_update().clone()
    }
}

/// Assemble independent host responses without dropping successful fields.
#[must_use]
pub fn snapshot_from_results(responses: [Result<serde_json::Value, String>; 6]) -> HostEvent {
    let mut unavailable = Vec::new();
    let mut fields = responses
        .into_iter()
        .zip([
            "drones",
            "tasks",
            "workflows",
            "monitors",
            "plugins",
            "settings",
        ])
        .map(|(result, name)| match result {
            Ok(value) => value,
            Err(_) => {
                unavailable.push(name.to_owned());
                serde_json::Value::Null
            }
        })
        .collect::<Vec<_>>()
        .into_iter();
    let drones = fields.next().unwrap_or_default();
    let raw_tasks = fields.next().unwrap_or_default();
    let tasks = match serde_json::from_value(raw_tasks) {
        Ok(tasks) => tasks,
        Err(_) => {
            if !unavailable.iter().any(|field| field == "tasks") {
                unavailable.push("tasks".to_owned());
            }
            Vec::new()
        }
    };
    HostEvent::Snapshot {
        drones,
        tasks,
        workflows: fields.next().unwrap_or_default(),
        monitors: fields.next().unwrap_or_default(),
        plugins: fields.next().unwrap_or_default(),
        settings: fields.next().unwrap_or_default(),
        unavailable,
    }
}

#[cfg(test)]
mod snapshot_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn plugin_requests_cross_bridge_and_wire_encoding_without_changes() {
        let (ui, mut host) = channel();
        let requests = [
            PluginRequest::Install {
                id: "publisher/plugin@1.2.3".into(),
            },
            PluginRequest::Link {
                path: "/synthetic/plugin path".into(),
            },
            PluginRequest::Enable {
                id: "publisher/plugin".into(),
            },
            PluginRequest::RunPinned {
                id: "publisher/plugin@1.2.3".into(),
                action: "read --literal".into(),
            },
        ];
        for expected in requests {
            ui.try_send(HostCommand::Plugin(expected.clone())).unwrap();
            let HostCommand::Plugin(actual) = host.commands.try_recv().unwrap() else {
                panic!("expected plugin request");
            };
            assert_eq!(actual, expected);
            let payload = serde_json::to_value(&actual).unwrap();
            let decoded: PluginRequest = serde_json::from_value(payload).unwrap();
            assert_eq!(decoded, expected);
        }
    }

    #[test]
    fn has_changed_tracks_unseen_host_values() {
        let (mut ui, host) = channel();
        assert!(!ui.has_changed());
        host.events.send(HostEvent::Ready).unwrap();
        assert!(ui.has_changed());
        assert!(ui.has_changed());
        assert_eq!(ui.latest(), HostEvent::Ready);
        assert!(!ui.has_changed());
        host.events.send(HostEvent::Ready).unwrap();
        assert!(ui.has_changed());
        let _ = ui.latest();
        drop(host);
        assert!(ui.has_changed());
        assert_eq!(ui.latest(), HostEvent::Ready);
    }

    #[test]
    fn snapshot_retains_successful_fields_and_marks_failed_or_invalid_fields() {
        let snapshot = snapshot_from_results([
            Ok(json!([{ "id": "drone" }])),
            Ok(json!("invalid tasks")),
            Ok(json!([{ "id": "workflow" }])),
            Err("old host".into()),
            Ok(json!([{ "id": "plugin" }])),
            Ok(json!({ "profile": "default" })),
        ]);
        match snapshot {
            HostEvent::Snapshot {
                drones,
                tasks,
                workflows,
                monitors,
                plugins,
                settings,
                unavailable,
            } => {
                assert_eq!(drones[0]["id"], "drone");
                assert!(tasks.is_empty());
                assert_eq!(workflows[0]["id"], "workflow");
                assert!(monitors.is_null());
                assert_eq!(plugins[0]["id"], "plugin");
                assert_eq!(settings["profile"], "default");
                assert!(unavailable.contains(&"tasks".to_owned()));
                assert!(unavailable.contains(&"monitors".to_owned()));
            }
            _ => panic!("expected snapshot"),
        }
    }
}
