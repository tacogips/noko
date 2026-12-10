//! Host-authoritative task and settings requests from a TUI client.
use std::{path::Path, sync::Arc};

use noko_app_core::tui_bridge::{SettingsRequest, TaskRequest};
use noko_tasks::{KanbanStatus, TaskStore, WorkItemId};
use serde_json::{Value, json};

/// Handle typed requests on the host, preserving the task store's revision fences.
pub(crate) fn dispatch(op: &str, args: &Value, root: &Path) -> Option<Result<Value, String>> {
    match op {
        "tui.task" => Some(task(args, root)),
        "tui.settings_change" => Some(settings(args, root)),
        _ => None,
    }
}

fn task(args: &Value, root: &Path) -> Result<Value, String> {
    let request: TaskRequest = serde_json::from_value(args.clone()).map_err(|e| e.to_string())?;
    let dir = root.join("tasks");
    noko_fsafe::ensure_private_dir(&dir, &Default::default()).map_err(|e| e.to_string())?;
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let store = noko_tasks::SqliteTaskStore::open(&dir.join("tasks.sqlite"), clock)
        .map_err(|e| e.to_string())?;
    let id = |raw: &str| {
        raw.parse()
            .map(WorkItemId)
            .map_err(|_| "invalid task id".to_owned())
    };
    match request {
        TaskRequest::Move {
            task_id,
            status,
            revision,
        } => {
            let item = store
                .set_status(&id(&task_id)?, status, revision)
                .map_err(|e| e.to_string())?;
            serde_json::to_value(item).map_err(|e| e.to_string())
        }
        TaskRequest::Cancel { task_id, revision } => {
            let item = store
                .set_status(&id(&task_id)?, KanbanStatus::Cancelled, revision)
                .map_err(|e| e.to_string())?;
            serde_json::to_value(item).map_err(|e| e.to_string())
        }
        TaskRequest::Approve {
            task_id,
            zones,
            approval_digest,
        } => {
            store
                .approve_proposed_item(&id(&task_id)?, zones, &approval_digest)
                .map_err(|e| e.to_string())?;
            Ok(json!({"approved": true}))
        }
        TaskRequest::Claim { .. } => Err("task claiming requires host scheduler authority".into()),
    }
}

fn settings(args: &Value, root: &Path) -> Result<Value, String> {
    let request: SettingsRequest =
        serde_json::from_value(args.clone()).map_err(|e| e.to_string())?;
    match request {
        SettingsRequest::SelectProfile { profile } => {
            // Profile selection uses the same validated, private marker as the CLI.
            // Do not create profiles as a side effect of a client request.
            if profile != "default"
                && (!super::profile::validate(&profile)
                    || !super::profile::root(root, &profile).is_dir())
            {
                return Err("unknown or invalid profile".into());
            }
            super::profile::activate(root, &profile)?;
            Ok(json!({"profile": profile}))
        }
        SettingsRequest::SetMonitorInterval { interval } => {
            let seconds = parse_monitor_interval(&interval)?;
            let root = noko_fsafe::Root::open(root, false, None).map_err(|e| e.to_string())?;
            root.write_atomic(
                "monitor-interval-seconds",
                seconds.to_string().as_bytes(),
                0o600,
            )
            .map_err(|e| e.to_string())?;
            Ok(json!({"monitor_interval": format!("{seconds}s")}))
        }
    }
}

fn parse_monitor_interval(raw: &str) -> Result<u64, String> {
    let raw = raw.trim();
    let (number, multiplier) = if let Some(value) = raw.strip_suffix('s') {
        (value, 1_u64)
    } else if let Some(value) = raw.strip_suffix('m') {
        (value, 60_u64)
    } else {
        (raw, 1_u64)
    };
    let seconds = number
        .parse::<u64>()
        .ok()
        .and_then(|n| n.checked_mul(multiplier))
        .ok_or("invalid monitor interval")?;
    if !(1..=86_400).contains(&seconds) {
        return Err("monitor interval must be between 1s and 86400s".into());
    }
    Ok(seconds)
}

pub(crate) fn monitor_interval(root: &Path) -> Result<Option<u64>, String> {
    let root = noko_fsafe::Root::open(root, false, None).map_err(|e| e.to_string())?;
    match root.read_file("monitor-interval-seconds", 64) {
        Ok(bytes) => {
            let text = std::str::from_utf8(&bytes).map_err(|e| e.to_string())?;
            parse_monitor_interval(text).map(Some)
        }
        Err(noko_fsafe::FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            Ok(None)
        }
        Err(error) => Err(error.to_string()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_tasks::{CreateWorkItem, WorkItemKind};

    #[test]
    fn task_move_and_cancel_enforce_revision() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let task_dir = root.join("tasks");
        noko_fsafe::ensure_private_dir(&task_dir, &Default::default()).unwrap();
        let store = noko_tasks::SqliteTaskStore::open(
            &task_dir.join("tasks.sqlite"),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        let item = store
            .create_item(CreateWorkItem {
                kind: WorkItemKind::Task,
                title: "test".into(),
                parent: None,
                status: KanbanStatus::Backlog,
            })
            .unwrap();
        let id = item.id.0.to_string();
        let send =
            |request| dispatch("tui.task", &serde_json::to_value(request).unwrap(), &root).unwrap();
        send(TaskRequest::Move {
            task_id: id.clone(),
            status: KanbanStatus::Todo,
            revision: item.revision,
        })
        .expect("host accepts a current revision");
        assert!(
            send(TaskRequest::Cancel {
                task_id: id.clone(),
                revision: item.revision
            })
            .is_err()
        );
        assert!(
            send(TaskRequest::Cancel {
                task_id: id,
                revision: item.revision + 1
            })
            .is_ok()
        );
    }

    #[test]
    fn profile_selection_is_host_validated_and_persisted() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        std::fs::create_dir_all(root.join("profiles/allowed")).unwrap();
        let send = |profile: &str| {
            dispatch(
                "tui.settings_change",
                &serde_json::to_value(SettingsRequest::SelectProfile {
                    profile: profile.into(),
                })
                .unwrap(),
                &root,
            )
            .unwrap()
        };
        assert!(send("allowed").is_ok());
        assert_eq!(
            super::super::profile::resolve(&root, None).unwrap(),
            "allowed"
        );
        assert!(send("../invalid").is_err());
        assert!(send("unknown").is_err());
        assert_eq!(
            super::super::profile::resolve(&root, None).unwrap(),
            "allowed"
        );
    }

    #[test]
    fn monitor_interval_is_validated_persisted_and_reported() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let send = |interval: &str| {
            dispatch(
                "tui.settings_change",
                &serde_json::to_value(SettingsRequest::SetMonitorInterval {
                    interval: interval.into(),
                })
                .unwrap(),
                &root,
            )
            .unwrap()
        };
        assert!(send("15m").is_ok());
        assert!(send("0s").is_err());
        assert!(send("86401s").is_err());
        assert_eq!(monitor_interval(&root).unwrap(), Some(900));
        assert_eq!(
            super::super::tui_snapshot::settings(&root).unwrap()["monitor_interval"],
            "900s"
        );
    }

    #[test]
    fn host_rejects_unsupported_authority_and_invalid_approval() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let send =
            |request| dispatch("tui.task", &serde_json::to_value(request).unwrap(), &root).unwrap();
        assert!(
            send(TaskRequest::Claim {
                topic_id: "topic".into(),
                drone_id: "drone".into(),
                origin: noko_tasks::TaskOrigin::Planned
            })
            .is_err()
        );
        assert!(
            send(TaskRequest::Approve {
                task_id: "invalid".into(),
                zones: vec![],
                approval_digest: "digest".into()
            })
            .is_err()
        );
        assert!(
            dispatch(
                "tui.settings_change",
                &serde_json::to_value(SettingsRequest::SelectProfile {
                    profile: "test".into()
                })
                .unwrap(),
                &root
            )
            .unwrap()
            .is_err()
        );
    }
}
