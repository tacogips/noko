//! Discover persisted serve sessions and manage their ephemeral monitors.
use noko_sqlitex::turso::params;
use std::{collections::HashMap, sync::Arc, time::Duration};

use noko_orchestrator::monitor::instance::MonitorConfig;
use noko_session::{SessionId, SessionStore};
use tokio_util::sync::CancellationToken;

use super::{monitor_supervisor::MonitorSupervisor, monitor_target::SessionMonitorTarget};
use crate::composition::Composition;

pub(super) struct Seen {
    updated_at: chrono::DateTime<chrono::Utc>,
    lineage: Option<noko_workflow::loop_evidence::RecoveryLineage>,
    terminal: bool,
    last_attach: chrono::DateTime<chrono::Utc>,
    monitored: bool,
    current_step: Option<noko_workflow::model::StepId>,
}

pub(super) async fn run(
    ctx: Composition,
    store: Arc<noko_store_sqlite::SqliteStore>,
    cancel: CancellationToken,
    mut resume_rx: tokio::sync::mpsc::UnboundedReceiver<String>,
    notifier: Arc<super::monitor_resume::ResumeNotifier>,
    timings: super::super::MonitorTimings,
) -> Result<(), String> {
    let clock = ctx.clock();
    let redactor = ctx.redactor();
    // Every monitor process for this database holds the same OS lifetime lock.
    // A killed process loses its lock; only the next owner can reset its epochs.
    let owner = loop {
        let owner_store = store.clone();
        let acquired =
            tokio::task::spawn_blocking(move || super::monitor_owner::try_acquire(&owner_store))
                .await
                .map_err(|error| format!("monitor owner task failed: {error}"))?;
        match acquired {
            Ok(Some(owner)) => break owner,
            Ok(None) => {}
            Err(error) => eprintln!(
                "monitor owner acquisition failed: {}",
                redactor.redact_str(&error)
            ),
        }
        tokio::select! {
            () = cancel.cancelled() => return Ok(()),
            () = clock.sleep(timings.ownership_retry) => {}
        }
    };
    let mut supervisor = MonitorSupervisor::new(cancel.clone(), clock.clone(), redactor.clone());
    supervisor.retain_owner(Arc::new(owner));
    let mut seen = HashMap::<String, Seen>::new();
    loop {
        if let Err(error) = scan(
            &store,
            &mut supervisor,
            &mut seen,
            clock.now(),
            &redactor,
            &notifier,
            (
                timings,
                monitor_interval_or_default(&ctx.app_root, &redactor),
            ),
        )
        .await
        {
            eprintln!("monitor discovery failed: {}", redactor.redact_str(&error));
        }
        tokio::select! {
            () = cancel.cancelled() => break,
            () = clock.sleep(timings.poll) => {},
            Some(id) = resume_rx.recv() => {
                let settings = (timings, monitor_interval_or_default(&ctx.app_root, &redactor));
                if let Err(error) = forced_resume(
                    &store, &mut supervisor, &mut seen, (id, clock.now()),
                    &redactor, &notifier, settings,
                ).await {
                    eprintln!("monitor resume failed: {}", redactor.redact_str(&error));
                }
            }
        }
    }
    supervisor.shutdown().await
}

fn monitor_interval_or_default(
    root: &std::path::Path,
    redactor: &noko_redact::Redactor,
) -> Option<u64> {
    match crate::composition::instances::tui_control::monitor_interval(root) {
        Ok(interval) => interval,
        Err(error) => {
            eprintln!(
                "monitor interval override unavailable: {}",
                redactor.redact_str(&error)
            );
            None
        }
    }
}

pub(super) async fn scan(
    store: &Arc<noko_store_sqlite::SqliteStore>,
    supervisor: &mut MonitorSupervisor,
    seen: &mut HashMap<String, Seen>,
    now: chrono::DateTime<chrono::Utc>,
    redactor: &noko_redact::Redactor,
    notifier: &Arc<super::monitor_resume::ResumeNotifier>,
    settings: (super::super::MonitorTimings, Option<u64>),
) -> Result<(), String> {
    let (timings, interval_override) = settings;
    let scan_store = store.clone();
    let ids = tokio::task::spawn_blocking(move || {
        scan_store
            .transaction(|tx| {
                let mut stmt = tx
                    .connection()
                    .prepare("SELECT s.session_id, s.header_json FROM workflow_runtime_snapshots s JOIN workflow_serve_admissions a ON a.session_id=s.session_id")
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                let rows = stmt
                    .query_map([], |row| {
                        Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
                    })
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                rows.collect::<Result<Vec<_>, _>>()
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
            })
            .map_err(|e| e.to_string())
    })
    .await
    .map_err(|error| format!("monitor discovery task failed: {error}"))??;
    for (id, header) in ids {
        let session = match SessionId::new(id.clone()) {
            Ok(session) => session,
            Err(error) => {
                eprintln!(
                    "monitor discovery invalid session: {}",
                    redactor.redact_str(&error.to_string())
                );
                continue;
            }
        };
        let snapshot: noko_session::SessionSnapshot = match serde_json::from_str(&header) {
            Ok(snapshot) => snapshot,
            Err(error) => {
                eprintln!(
                    "monitor discovery invalid snapshot: {}",
                    redactor.redact_str(&error.to_string())
                );
                continue;
            }
        };
        let terminal = snapshot.status.is_terminal();
        let previous = seen.get(&id);
        let should_attach = !terminal
            && previous.is_none_or(|p| {
                p.terminal
                    || p.current_step != snapshot.current_step_id
                    || (!p.monitored
                        && (p.updated_at != snapshot.updated_at
                            || p.lineage != snapshot.recovery_lineage))
                    || (p.monitored
                        && supervisor.attachment_finished(&id)
                        && (p.updated_at != snapshot.updated_at
                            || p.lineage != snapshot.recovery_lineage
                            || now.signed_duration_since(p.last_attach)
                                >= chrono::Duration::from_std(timings.reattach_backoff)
                                    .unwrap_or(chrono::Duration::MAX)))
            });
        if should_attach {
            let lookup_store = store.clone();
            let lookup_session = session.clone();
            let lookup_step = snapshot.current_step_id.clone();
            let (escalated, config) = tokio::task::spawn_blocking(move || {
                Ok::<_, String>((
                    lookup_store
                        .monitor_escalation_unchanged(&lookup_session)
                        .map_err(|e| e.to_string())?,
                    config_for(&lookup_store, &lookup_session, lookup_step.as_ref())?,
                ))
            })
            .await
            .map_err(|e| e.to_string())??;
            let Some(mut config) = config.filter(|_| !escalated) else {
                let target = Arc::new(
                    SessionMonitorTarget::new(
                        store.clone(),
                        session,
                        redactor.clone(),
                        Some(notifier.clone()),
                    )
                    .with_drain_timings(timings.drain_timeout, timings.drain_poll),
                );
                supervisor
                    .on_forced_resume(id.clone(), false, target, MonitorConfig::default())
                    .await?;
                seen.insert(
                    id,
                    Seen {
                        updated_at: snapshot.updated_at,
                        lineage: snapshot.recovery_lineage,
                        terminal,
                        last_attach: now,
                        monitored: false,
                        current_step: snapshot.current_step_id,
                    },
                );
                continue;
            };
            if let Some(seconds) = interval_override {
                config.interval = Duration::from_secs(seconds);
            }
            let target = Arc::new(
                SessionMonitorTarget::new(
                    store.clone(),
                    session,
                    redactor.clone(),
                    Some(notifier.clone()),
                )
                .with_drain_timings(timings.drain_timeout, timings.drain_poll),
            );
            supervisor
                .on_forced_resume(id.clone(), true, target, config)
                .await?;
        }
        let (updated_at, lineage, last_attach) = if should_attach || previous.is_none() {
            (snapshot.updated_at, snapshot.recovery_lineage, now)
        } else {
            let previous = previous.ok_or("missing monitor state")?;
            (
                previous.updated_at,
                previous.lineage.clone(),
                previous.last_attach,
            )
        };
        let monitored = should_attach || previous.is_some_and(|p| p.monitored);
        seen.insert(
            id,
            Seen {
                updated_at,
                lineage,
                terminal,
                last_attach,
                monitored,
                current_step: snapshot.current_step_id,
            },
        );
    }
    Ok(())
}

async fn forced_resume(
    store: &Arc<noko_store_sqlite::SqliteStore>,
    supervisor: &mut MonitorSupervisor,
    seen: &mut HashMap<String, Seen>,
    event: (String, chrono::DateTime<chrono::Utc>),
    redactor: &noko_redact::Redactor,
    notifier: &Arc<super::monitor_resume::ResumeNotifier>,
    settings: (super::super::MonitorTimings, Option<u64>),
) -> Result<(), String> {
    let (timings, interval_override) = settings;
    let (id, now) = event;
    let session = SessionId::new(id.clone()).map_err(|error| error.to_string())?;
    let lookup_store = store.clone();
    let lookup_session = session.clone();
    let loaded = tokio::task::spawn_blocking(move || {
        if !lookup_store
            .is_serve_admitted(&lookup_session)
            .map_err(|e| e.to_string())?
        {
            return Ok::<_, String>(None);
        }
        let snapshot = lookup_store
            .load(&lookup_session)
            .map_err(|e| e.to_string())?;
        let config = config_for(
            &lookup_store,
            &lookup_session,
            snapshot.current_step_id.as_ref(),
        )?;
        Ok(config.map(|config| (snapshot, config)))
    })
    .await
    .map_err(|e| e.to_string())??;
    let Some((snapshot, mut config)) = loaded else {
        return Ok(());
    };
    if let Some(seconds) = interval_override {
        config.interval = Duration::from_secs(seconds);
    }
    let target = Arc::new(
        SessionMonitorTarget::new(
            store.clone(),
            session,
            redactor.clone(),
            Some(notifier.clone()),
        )
        .with_drain_timings(timings.drain_timeout, timings.drain_poll),
    );
    supervisor
        .on_forced_resume(id.clone(), true, target, config)
        .await?;
    seen.insert(
        id,
        Seen {
            updated_at: snapshot.updated_at,
            lineage: snapshot.recovery_lineage,
            terminal: snapshot.status.is_terminal(),
            last_attach: now,
            monitored: true,
            current_step: snapshot.current_step_id,
        },
    );
    Ok(())
}

pub(in crate::composition::serve) fn config_for(
    store: &noko_store_sqlite::SqliteStore,
    session: &SessionId,
    current_step: Option<&noko_workflow::model::StepId>,
) -> Result<Option<MonitorConfig>, String> {
    let admission = store
        .transaction(|tx| {
            let mut stmt = tx
                .connection()
                .prepare(
                    "SELECT admission_json FROM workflow_execution_admissions WHERE session_id=?1",
                )
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            let mut rows = stmt
                .query(params![session.as_str()])
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            match rows
                .next()
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?
            {
                Some(row) => row
                    .get::<_, Vec<u8>>(0)
                    .map(Some)
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string())),
                None => Ok(None),
            }
        })
        .map_err(|e| e.to_string())?;
    let Some(bytes) = admission else {
        return Ok(None);
    };
    let value: serde_json::Value = serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
    let config: noko_workflow::model::MonitorInstanceConfig =
        if let Some(workflow) = value.get("monitorWorkflow") {
            let authored = serde_json::from_value(workflow.clone())
                .map_err(|e| format!("invalid monitor workflow: {e}"))?;
            let definition = noko_workflow::model::WorkflowDefinition::materialize(authored)
                .map_err(|e| e.to_string())?;
            let step = current_step.and_then(|id| definition.steps().iter().find(|s| &s.id == id));
            let node = step.and_then(|step| {
                definition
                    .authored()
                    .nodes
                    .iter()
                    .find(|n| n.id == step.node_id)
            });
            noko_workflow::model::resolve_monitor_instance(
                definition.authored().defaults.monitor_instance.as_ref(),
                node.and_then(|n| n.monitor_instance.as_ref()),
                step.and_then(|s| s.monitor_instance.as_ref()),
            )
        } else {
            let Some(policy) = value.get("monitorPolicy").filter(|v| !v.is_null()) else {
                return Ok(None);
            };
            serde_json::from_value(policy.clone()).map_err(|e| e.to_string())?
        };
    Ok(
        (config.enabled && config.interval_seconds > 0).then_some(MonitorConfig {
            interval: Duration::from_secs(config.interval_seconds),
            max_instance_restarts: config.max_instance_restarts,
        }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_interval_override_falls_back_to_instance_setting() {
        let root = tempfile::tempdir().unwrap();
        let redactor = noko_redact::Redactor::new();
        assert_eq!(monitor_interval_or_default(root.path(), &redactor), None);
        std::fs::write(root.path().join("monitor-interval-seconds"), "invalid").unwrap();
        assert_eq!(monitor_interval_or_default(root.path(), &redactor), None);
        std::fs::write(root.path().join("monitor-interval-seconds"), "42").unwrap();
        assert_eq!(
            monitor_interval_or_default(root.path(), &redactor),
            Some(42)
        );
    }

    #[test]
    fn policy_comes_from_session_admission() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().canonicalize().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&path).unwrap(),
        );
        let id = SessionId::new("policy-test").unwrap();
        store.transaction(|tx| {
            tx.connection().execute(
                "INSERT INTO workflow_execution_owners(session_id,owner,workflow_name) VALUES(?1,'test','fixture')",
                params![id.as_str()],
            ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            tx.connection().execute(
                "INSERT INTO workflow_execution_admissions(session_id, version, admission_json) VALUES(?1, 1, ?2)",
                params![id.as_str(), br#"{"monitorPolicy":{"enabled":true,"intervalSeconds":17,"maxInstanceRestarts":2}}"#.as_slice()],
            ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            Ok(())
        }).unwrap();
        let config = config_for(&store, &id, None).unwrap().unwrap();
        assert_eq!(config.interval, Duration::from_secs(17));
        assert_eq!(config.max_instance_restarts, 2);
        let admission = serde_json::json!({"monitorWorkflow": {
            "id":"policy-fixture", "defaults":{"monitorInstance":{"enabled":true,"intervalSeconds":99}},
            "nodes":[{"id":"n","kind":"projection","monitorInstance":{"intervalSeconds":21}}],
            "steps":[{"id":"s","nodeId":"n","monitorInstance":{"maxInstanceRestarts":1}}]
        }});
        store.transaction(|tx| {
            tx.connection().execute("UPDATE workflow_execution_admissions SET admission_json=?2 WHERE session_id=?1", params![id.as_str(), serde_json::to_vec(&admission).unwrap()])
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            Ok(())
        }).unwrap();
        let step = noko_workflow::model::StepId::new("s").unwrap();
        let config = config_for(&store, &id, Some(&step)).unwrap().unwrap();
        assert_eq!(config.interval, Duration::from_secs(21));
        assert_eq!(config.max_instance_restarts, 1);
    }

    #[test]
    fn discovery_timings_can_be_configured() {
        let timings = super::super::super::MonitorTimings {
            poll: Duration::from_millis(11),
            reattach_backoff: Duration::from_millis(22),
            ownership_retry: Duration::from_millis(33),
            drain_timeout: Duration::from_millis(44),
            drain_poll: Duration::from_millis(5),
        };
        assert_eq!(timings.poll, Duration::from_millis(11));
        assert_eq!(timings.reattach_backoff, Duration::from_millis(22));
        assert_eq!(timings.ownership_retry, Duration::from_millis(33));
        assert_eq!(timings.drain_timeout, Duration::from_millis(44));
        assert_eq!(timings.drain_poll, Duration::from_millis(5));
    }
}
