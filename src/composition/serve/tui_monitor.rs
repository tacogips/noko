//! Projection and guarded controls for the running serve's monitor authority.
use noko_sqlitex::turso::params;
use std::sync::Arc;

use noko_app_core::tui_bridge::{ManualAction, ManualControl};
use noko_orchestrator::monitor::instance::MonitorTarget;
use noko_session::store::StoreError;
use noko_store_sqlite::SqliteStore;
use serde_json::{Value, json};

pub(super) fn snapshot(store: &SqliteStore) -> Result<Value, StoreError> {
    store.transaction(|tx| {
        let mut statement = tx
            .connection()
            .prepare(
                "SELECT session_id, epoch, active, intervention_count, restart_count \
             FROM workflow_monitor_authority ORDER BY session_id",
            )
            .map_err(|error| StoreError::Backend(error.to_string()))?;
        let rows = statement
            .query_map([], |row| {
                Ok(json!({
                    "session_id": row.get::<_, String>(0)?,
                    "epoch": row.get::<_, i64>(1)?,
                    "active": row.get::<_, i64>(2).map(|v| v != 0)?,
                    "intervention_count": row.get::<_, i64>(3)?,
                    "restart_count": row.get::<_, i64>(4)?,
                }))
            })
            .map_err(|error| StoreError::Backend(error.to_string()))?;
        let entries = rows
            .collect::<Result<Vec<_>, _>>()
            .map_err(|error| StoreError::Backend(error.to_string()))?;
        Ok(Value::Array(entries))
    })
}

pub(super) fn manual_control(
    store: &Arc<SqliteStore>,
    notifier: Option<Arc<super::lifecycle::monitor_resume::ResumeNotifier>>,
    args: &Value,
) -> Value {
    let result = (|| -> Result<Value, String> {
        let request: ManualControl = serde_json::from_value(args.clone())
            .map_err(|_| "invalid manual control request".to_owned())?;
        let session =
            noko_session::SessionId::new(&request.session_id).map_err(|error| error.to_string())?;
        let target = super::lifecycle::monitor_target::SessionMonitorTarget::new(
            store.clone(),
            session.clone(),
            noko_redact::Redactor::new(),
            notifier.clone(),
        );
        match request.action {
            ManualAction::Intervene => {
                let epoch =
                    i64::try_from(request.epoch).map_err(|_| "invalid monitor epoch".to_owned())?;
                let recorded = store
                    .increment_monitor_intervention(&session, epoch)
                    .map_err(|error| error.to_string())?;
                if !recorded {
                    return Err("stale, inactive, or exhausted monitor authority".into());
                }
                target.intervene(request.epoch).map(|()| Value::Null)
            }
            ManualAction::Handover => target.handover(request.epoch).map(Value::String),
            ManualAction::CancelAndDrain => {
                if notifier.is_none() {
                    return Err(
                        "durable monitor authority and confirmed-drain control are unavailable"
                            .into(),
                    );
                }
                target.cancel_and_drain(request.epoch).map(|()| Value::Null)
            }
            ManualAction::Restart => {
                use noko_session::SessionStore;
                if notifier.is_none() {
                    return Err(
                        "durable monitor authority and confirmed-drain control are unavailable"
                            .into(),
                    );
                }
                let handover = target.handover(request.epoch)?;
                let epoch =
                    i64::try_from(request.epoch).map_err(|_| "invalid monitor epoch".to_owned())?;
                let drained = store
                    .transaction(|tx| {
                        tx.connection()
                            .query_row(
                                "SELECT EXISTS(SELECT 1 FROM workflow_monitor_authority a \
                         JOIN workflow_runtime_snapshots s ON s.session_id=a.session_id \
                         JOIN workflow_execution_owners o ON o.session_id=a.session_id \
                         JOIN workflow_monitor_drains d ON d.session_id=a.session_id \
                         AND d.epoch=a.epoch AND d.snapshot_header=s.header_json \
                         WHERE a.session_id=?1 AND a.epoch=?2 AND a.active=1)",
                                params![session.as_str(), epoch],
                                |row| row.get::<_, i64>(0).map(|v| v != 0),
                            )
                            .map_err(|error| StoreError::Backend(error.to_string()))
                    })
                    .map_err(|error| error.to_string())?;
                if !drained {
                    return Err("restart requires a confirmed drain".into());
                }
                let snapshot = store.load(&session).map_err(|error| error.to_string())?;
                let config = super::lifecycle::monitor_discovery::config_for(
                    store,
                    &session,
                    snapshot.current_step_id.as_ref(),
                )?
                .ok_or("monitor policy unavailable")?;
                if !target.reserve_restart(request.epoch, config.max_instance_restarts)? {
                    return Err("stale authority or restart limit reached".into());
                }
                target
                    .restart(request.epoch, &handover)
                    .map(|()| Value::Null)
            }
        }
    })();
    match result {
        Ok(value) => json!({"ok": true, "result": value}),
        Err(error) => json!({"ok": false, "error": error}),
    }
}

pub(super) async fn manual_control_blocking(
    store: Arc<SqliteStore>,
    notifier: Option<Arc<super::lifecycle::monitor_resume::ResumeNotifier>>,
    args: Value,
) -> Value {
    tokio::task::spawn_blocking(move || manual_control(&store, notifier, &args))
        .await
        .unwrap_or_else(|_| json!({"ok": false, "error": "monitor control task failed"}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(flavor = "current_thread")]
    async fn manual_control_dispatch_runs_on_blocking_pool() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().canonicalize().unwrap().join("sessions");
        noko_fsafe::ensure_private_dir(&dir, &Default::default()).unwrap();
        let store = Arc::new(SqliteStore::from_database(
            noko_store_sqlite::schema::open(&dir).unwrap(),
        ));
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let locked_store = store.clone();
        let holder = std::thread::spawn(move || {
            locked_store
                .transaction(|_| {
                    entered_tx.send(()).unwrap();
                    let _ = release_rx.recv_timeout(std::time::Duration::from_secs(3));
                    Ok(())
                })
                .unwrap();
        });
        entered_rx.recv().unwrap();
        let mut dispatch = tokio::spawn(manual_control_blocking(
            store,
            None,
            json!({"session_id": "synthetic-session", "epoch": 1, "action": "Intervene"}),
        ));
        let started = std::time::Instant::now();
        tokio::select! {
            result = &mut dispatch => panic!("control completed while store was locked: {result:?}"),
            _ = tokio::time::sleep(std::time::Duration::from_millis(100)) => {}
        }
        assert!(started.elapsed() < std::time::Duration::from_secs(2));
        release_tx.send(()).unwrap();
        holder.join().unwrap();
        let result = dispatch.await.unwrap();
        assert_eq!(result["ok"], false);
        assert_eq!(
            result["error"],
            "stale, inactive, or exhausted monitor authority"
        );
    }

    #[test]
    fn reads_authority_from_the_supplied_store() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().canonicalize().unwrap().join("sessions");
        noko_fsafe::ensure_private_dir(&dir, &Default::default()).unwrap();
        let store = SqliteStore::from_database(noko_store_sqlite::schema::open(&dir).unwrap());
        store
            .transaction(|tx| {
                tx.connection().execute(
                "INSERT INTO workflow_monitor_authority VALUES ('synthetic-session', 3, 1, 2, 1)",
                [],
            )
                .map_err(|e| StoreError::Backend(e.to_string()))?;
                Ok(())
            })
            .unwrap();
        assert_eq!(
            snapshot(&store).unwrap(),
            json!([{
                "session_id": "synthetic-session",
                "epoch": 3,
                "active": true,
                "intervention_count": 2,
                "restart_count": 1,
            }])
        );
    }

    #[test]
    fn manual_controls_reject_unavailable_and_stale_authority() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().canonicalize().unwrap().join("sessions");
        noko_fsafe::ensure_private_dir(&dir, &Default::default()).unwrap();
        let store = Arc::new(SqliteStore::from_database(
            noko_store_sqlite::schema::open(&dir).unwrap(),
        ));
        store
            .transaction(|tx| {
                tx.connection().execute(
                "INSERT INTO workflow_monitor_authority VALUES ('synthetic-session', 3, 1, 0, 0)",
                [],
            ).map_err(|e| StoreError::Backend(e.to_string()))?;
                Ok(())
            })
            .unwrap();
        for action in ["Intervene", "Handover", "CancelAndDrain", "Restart"] {
            let result = manual_control(
                &store,
                None,
                &json!({
                    "session_id": "synthetic-session", "epoch": 2, "action": action,
                }),
            );
            assert_eq!(result["ok"], false, "{action}: {result}");
        }
        for action in ["CancelAndDrain", "Restart"] {
            let result = manual_control(
                &store,
                None,
                &json!({
                    "session_id": "synthetic-session", "epoch": 3, "action": action,
                }),
            );
            assert!(result["error"].as_str().unwrap().contains("unavailable"));
        }
    }
}
