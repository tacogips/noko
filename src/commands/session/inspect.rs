use super::Command;
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::{Composition, session_store::LocalSessionStore},
};
use noko_session::{SessionId, SessionStore};
use noko_sqlitex::turso::params;

fn sorted(mut value: serde_json::Value) -> serde_json::Value {
    value.sort_all_objects();
    value
}

pub(super) fn sort_snapshot_values(snapshot: &mut noko_session::SessionSnapshot) {
    snapshot.variables.sort_all_objects();
    snapshot.metadata.sort_all_objects();
    for execution in &mut snapshot.executions {
        execution.input_snapshot.sort_all_objects();
        if let Some(output) = &mut execution.accepted_output {
            output.sort_all_objects();
        }
        execution.metadata.sort_all_objects();
    }
    for message in &mut snapshot.messages {
        message.payload.sort_all_objects();
    }
}

pub(super) fn run(command: &Command, ctx: &Composition) -> Result<ExitStatus, String> {
    if command.top != TopLevel::Session {
        return Err(format!("loop {} is not yet available", command.action));
    }
    let store = LocalSessionStore::open(ctx).map_err(|e| e.to_string())?;
    match command.action.as_str() {
        "list" | "latest" => {
            let mut sessions = snapshots(&store)?;
            sessions.retain(|snapshot| {
                command
                    .value("workflow")
                    .is_none_or(|v| v == snapshot.workflow_id.as_str())
                    && command.value("status").is_none_or(|v| {
                        serde_json::to_value(snapshot.status)
                            .ok()
                            .and_then(|v| v.as_str().map(str::to_owned))
                            .as_deref()
                            == Some(v)
                    })
            });
            sessions.sort_by_key(|snapshot| std::cmp::Reverse(snapshot.created_at));
            let limit = command
                .value("limit")
                .map(str::parse::<usize>)
                .transpose()
                .map_err(|e| e.to_string())?
                .unwrap_or(10);
            sessions.truncate(if command.action == "latest" { 1 } else { limit });
            for snapshot in &mut sessions {
                sort_snapshot_values(snapshot);
            }
            if command.value("output") == Some("table") {
                println!("SESSION\tWORKFLOW\tSTATUS");
                for session in &sessions {
                    println!(
                        "{}\t{}\t{:?}",
                        session.session_id, session.workflow_id, session.status
                    );
                }
            } else if command.action == "latest" && command.value("output") == Some("json") {
                println!("{}", sorted(serde_json::json!(sessions.first())));
            } else {
                println!(
                    "{}",
                    serde_json::to_string(&sessions).map_err(|e| e.to_string())?
                );
            }
        }
        "handover" => {
            if command.value("principal").is_some() {
                return Err("custom handover principals are not supported locally".into());
            }
            let session = command.positional.first().ok_or("missing session id")?;
            let request_id = format!("handover-request-{}", noko_work::ids::new_local_suffix());
            let sinks = command
                .options
                .get("sink")
                .into_iter()
                .flatten()
                .map(|value| match value.as_str() {
                    "store" => Ok(noko_work::task::HandoverSinkKind::Store),
                    "gitRef" | "git-ref" => Ok(noko_work::task::HandoverSinkKind::GitRef),
                    "file" => Ok(noko_work::task::HandoverSinkKind::File),
                    "command" => Ok(noko_work::task::HandoverSinkKind::Command),
                    _ => Err("invalid sink"),
                })
                .collect::<Result<Vec<_>, _>>()?;
            let request = store
                .store
                .transaction(|tx| {
                    let task: String = tx
                        .connection()
                        .query_row(
                            "SELECT task_id FROM work_attempts WHERE session_id=?1",
                            params![session],
                            |row| row.get(0),
                        )
                        .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                    if command
                        .value("task")
                        .is_some_and(|expected| expected != task)
                    {
                        return Err(noko_session::StoreError::Backend(
                            "session task mismatch".into(),
                        ));
                    }
                    noko_work::workstore::request::request(
                        tx,
                        noko_work::workstore::request::RequestInput {
                            request_id: &request_id,
                            task_id: &task,
                            reason: command.value("reason").unwrap_or("manual"),
                            immediate: false,
                            target: None,
                            sinks: &sinks,
                            requested_at: chrono::Utc::now(),
                        },
                    )
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
                })
                .map_err(|e| e.to_string())?;
            println!(
                "{}",
                serde_json::to_string(&request).map_err(|e| e.to_string())?
            );
        }
        "reconcile" => {
            let hours = command
                .value("abandoned-after-hours")
                .unwrap_or("24")
                .parse::<i64>()
                .map_err(|e| e.to_string())?;
            if hours < 0 {
                return Err("abandoned-after-hours must be nonnegative".into());
            }
            let cutoff = chrono::Utc::now()
                .checked_sub_signed(chrono::Duration::try_hours(hours).ok_or("hours out of range")?)
                .ok_or("hours out of range")?;
            let selected = command.options.get("session");
            let mut candidates = Vec::new();
            for mut snapshot in snapshots(&store)? {
                if snapshot.status != noko_session::SessionStatus::Running
                    || snapshot.updated_at > cutoff
                    || selected
                        .is_some_and(|ids| !ids.iter().any(|id| id == snapshot.session_id.as_str()))
                {
                    continue;
                }
                let mut applied = false;
                let mut reason = "candidate".to_owned();
                match store.locks.acquire(snapshot.session_id.as_str(), false) {
                    Ok(_lock) if command.options.contains_key("apply") => {
                        let fresh = store
                            .store
                            .load(&snapshot.session_id)
                            .map_err(|e| e.to_string())?;
                        if fresh.updated_at != snapshot.updated_at
                            || fresh.status != snapshot.status
                        {
                            reason = "changed".into();
                        } else {
                            snapshot.status = noko_session::SessionStatus::Failed;
                            snapshot.failure_kind = Some(noko_session::FailureKind::Stalled);
                            snapshot.updated_at = chrono::Utc::now();
                            match store.store.save(&snapshot) {
                                Ok(()) => {
                                    applied = true;
                                    reason = "reconciled".into();
                                }
                                Err(error) => reason = format!("protected: {error}"),
                            }
                        }
                    }
                    Ok(_) => (),
                    Err(_) => reason = "locked or retired".into(),
                }
                candidates.push(sorted(serde_json::json!({"sessionId": snapshot.session_id, "applied": applied, "reason": reason})));
            }
            if command.value("output") == Some("text") {
                for candidate in &candidates {
                    println!("{candidate}");
                }
            } else {
                println!("{}", serde_json::json!({"sessions": candidates}));
            }
        }
        "monitor" => {
            let _event_root = &ctx
                .runtime_config()
                .map_err(|e| e.to_string())?
                .paths
                .event_root;
            for option in [
                "event-source",
                "scheduler-max-silence-seconds",
                "require-app",
                "app-profile",
            ] {
                if command.options.contains_key(option) {
                    return Err(format!("monitor option --{option} is not supported"));
                }
            }
            let timeout = command
                .value("timeout-seconds")
                .unwrap_or("30")
                .parse::<u64>()
                .map_err(|e| e.to_string())?;
            if !(1..=300).contains(&timeout) {
                return Err("timeout must be between 1 and 300 seconds".into());
            }
            let age = command
                .value("max-output-age-seconds")
                .map(str::parse::<i64>)
                .transpose()
                .map_err(|e| e.to_string())?;
            if age.is_some_and(|seconds| seconds < 0) {
                return Err("max-output-age-seconds must be nonnegative".into());
            }
            let mut sessions = snapshots(&store)?;
            sessions.retain(|s| {
                command
                    .value("workflow")
                    .is_none_or(|workflow| workflow == s.workflow_id.as_str())
            });
            let now = chrono::Utc::now();
            let entries: Vec<_> = sessions.iter().map(|snapshot| {
                let progress = noko_observe::summarize_snapshot(snapshot, now);
                let stale = age.is_some_and(|seconds| progress.latest_backend_event_age_ms.is_none_or(|ms| ms > seconds.saturating_mul(1000) as u64));
                sorted(serde_json::json!({"sessionId": snapshot.session_id, "workflowId": snapshot.workflow_id, "stale": stale, "progress": progress}))
            }).collect();
            if command.value("output") == Some("text") {
                for entry in &entries {
                    println!("{entry}");
                }
            } else {
                println!("{}", serde_json::json!({"sessions": entries}));
            }
        }
        "status" | "progress" | "health" | "export" | "step-runs" | "logs" => {
            let id = command.positional.first().ok_or("missing session id")?;
            let id = SessionId::new(id.clone()).map_err(|e| e.to_string())?;
            let snapshot = store.store.load(&id).map_err(|e| e.to_string())?;
            let value = match command.action.as_str() {
                "status" => {
                    let mut value = serde_json::to_value(&snapshot).map_err(|e| e.to_string())?;
                    value["session"] = serde_json::json!({"sessionId": snapshot.session_id});
                    Ok(value)
                }
                "step-runs" => Ok(serde_json::json!({"stepRuns": snapshot.executions})),
                "logs" => Ok(serde_json::json!({"logs": snapshot.executions.iter().filter_map(|execution| execution.metadata.get("recentBackendEvents").cloned()).collect::<Vec<_>>()})),
                "progress" => serde_json::to_value(noko_observe::summarize_snapshot(&snapshot, chrono::Utc::now())),
                "health" => {
                    let digest = noko_observe::summarize_snapshot(&snapshot, chrono::Utc::now());
                    let activity = match digest.latest_backend_event_age_ms {
                        Some(age) if age <= 30_000 => "active",
                        Some(age) if age <= 180_000 => "quiet",
                        Some(_) => "stalled-suspect",
                        None => "unknown",
                    };
                    Ok(serde_json::json!({"sessionId": snapshot.session_id, "backendActivity": activity, "progress": digest}))
                }
                _ => serde_json::to_value(snapshot),
            }
            .map_err(|e| e.to_string())?;
            println!("{}", sorted(value));
        }
        _ => return Err(format!("session {} is not yet available", command.action)),
    }
    Ok(ExitStatus::Success)
}

pub(super) fn snapshots(
    store: &LocalSessionStore,
) -> Result<Vec<noko_session::SessionSnapshot>, String> {
    let ids = store
        .store
        .transaction(|tx| {
            let mut stmt = tx
                .connection()
                .prepare("SELECT session_id FROM workflow_runtime_snapshots")
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            let rows = stmt
                .query_map([], |row| row.get::<_, String>(0))
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            rows.collect::<Result<Vec<_>, _>>()
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .map_err(|e| e.to_string())?;
    ids.into_iter()
        .map(|id| {
            let id = SessionId::new(id).map_err(|e| e.to_string())?;
            store.store.load(&id).map_err(|e| e.to_string())
        })
        .collect()
}
