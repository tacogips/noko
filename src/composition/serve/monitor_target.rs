//! Session-backed monitor authority; unavailable execution controls fail closed.
use noko_sqlitex::turso::params;
use std::{
    sync::{Arc, Mutex},
    time::Duration,
};

use noko_orchestrator::monitor::instance::{MonitorTarget, Observation};
use noko_session::{SessionId, SessionStore};

const UNAVAILABLE: &str = "durable monitor authority and confirmed-drain control are unavailable";

pub(in crate::composition::serve) struct SessionMonitorTarget {
    store: Arc<noko_store_sqlite::SqliteStore>,
    session: SessionId,
    redactor: noko_redact::Redactor,
    control: Option<Arc<super::monitor_resume::ResumeNotifier>>,
    progress: Mutex<Option<Progress>>,
    drain_timeout: Duration,
    drain_poll: Duration,
}

struct Progress {
    updated_at: chrono::DateTime<chrono::Utc>,
    step: Option<noko_workflow::model::StepId>,
    lineage: Option<noko_workflow::loop_evidence::RecoveryLineage>,
    unchanged_intervals: u8,
}

impl SessionMonitorTarget {
    pub(in crate::composition::serve) fn new(
        store: Arc<noko_store_sqlite::SqliteStore>,
        session: SessionId,
        redactor: noko_redact::Redactor,
        control: Option<Arc<super::monitor_resume::ResumeNotifier>>,
    ) -> Self {
        Self {
            store,
            session,
            redactor,
            control,
            progress: Mutex::new(None),
            drain_timeout: Duration::from_secs(30),
            drain_poll: Duration::from_millis(100),
        }
    }
    pub(super) fn with_drain_timings(mut self, timeout: Duration, poll: Duration) -> Self {
        self.drain_timeout = timeout;
        self.drain_poll = poll;
        self
    }
}

impl MonitorTarget for SessionMonitorTarget {
    fn attach(&self) -> Result<u64, String> {
        let authority = self
            .store
            .acquire_monitor(&self.session)
            .map_err(|e| e.to_string())?
            .ok_or_else(|| "monitor authority already held".to_owned())?;
        u64::try_from(authority.epoch).map_err(|e| e.to_string())
    }

    fn observe(&self, epoch: u64) -> Result<Observation, String> {
        let epoch = i64::try_from(epoch).map_err(|e| e.to_string())?;
        let header: String = self.store.transaction(|tx| {
            tx.connection().query_row(
                "SELECT s.header_json FROM workflow_runtime_snapshots s JOIN workflow_monitor_authority a ON a.session_id=s.session_id WHERE s.session_id=?1 AND a.epoch=?2 AND a.active=1",
                params![self.session.as_str(), epoch], |row| row.get(0),
            ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        }).map_err(|e| e.to_string())?;
        let snapshot: noko_session::SessionSnapshot =
            serde_json::from_str(&header).map_err(|e| e.to_string())?;
        if snapshot.status.is_terminal() {
            return Ok(Observation::Terminal);
        }
        let mut progress = self
            .progress
            .lock()
            .map_err(|_| "monitor progress lock poisoned")?;
        let unchanged = progress.as_ref().is_some_and(|previous| {
            previous.updated_at == snapshot.updated_at
                && previous.step == snapshot.current_step_id
                && previous.lineage == snapshot.recovery_lineage
        });
        let count = if unchanged {
            progress
                .as_ref()
                .map_or(0, |previous| previous.unchanged_intervals.saturating_add(1))
        } else {
            0
        };
        *progress = Some(Progress {
            updated_at: snapshot.updated_at,
            step: snapshot.current_step_id,
            lineage: snapshot.recovery_lineage,
            unchanged_intervals: count,
        });
        Ok(match count {
            0 => Observation::Healthy,
            1 => Observation::Anomaly,
            _ => Observation::StallExhausted,
        })
    }

    fn intervene(&self, epoch: u64) -> Result<(), String> {
        use noko_session::{
            CommunicationId, MessageDeliveryKind, MessageLifecycleStatus, WorkflowMessage,
        };
        use noko_store_sqlite::manager_control::ManagerPublication;

        let epoch = i64::try_from(epoch).map_err(|e| e.to_string())?;
        let owner: String = self
            .store
            .transaction(|tx| {
                tx.connection()
                    .query_row(
                        "SELECT owner FROM workflow_execution_owners WHERE session_id=?1",
                        params![self.session.as_str()],
                        |row| row.get(0),
                    )
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
            })
            .map_err(|e| e.to_string())?;
        let snapshot = self.store.load(&self.session).map_err(|e| e.to_string())?;
        let step = snapshot
            .current_step_id
            .clone()
            .ok_or("session has no current step")?;
        let origin = snapshot
            .executions
            .last()
            .ok_or("session has no execution")?;
        let request = serde_json::json!({"text": "The monitor detected an anomaly; inspect and recover the workflow."});
        let order = snapshot
            .messages
            .iter()
            .map(|m| m.created_order)
            .max()
            .unwrap_or(0)
            .saturating_add(1);
        let message = WorkflowMessage {
            communication_id: CommunicationId::new(format!("monitor-{epoch}-{order}"))
                .map_err(|e| e.to_string())?,
            from_step_id: origin.step_id.clone(),
            to_step_id: step,
            source_step_execution_id: origin.execution_id.clone(),
            lifecycle_status: MessageLifecycleStatus::Delivered,
            delivery_kind: MessageDeliveryKind::Direct,
            payload: request.clone(),
            created_order: order,
            created_at: chrono::Utc::now(),
            transition_condition: None,
        };
        self.store
            .publish_monitor_message(
                &ManagerPublication {
                    owner: &owner,
                    workflow_id: snapshot.workflow_id.as_str(),
                    expected: &snapshot,
                    operation: "send",
                    manager_session_id: None,
                    idempotency_key: None,
                    request: &request,
                    message: &message,
                },
                epoch,
            )
            .map_err(|e| e.to_string())?;
        if snapshot.status == noko_session::SessionStatus::Suspended {
            let control = self.control.as_ref().ok_or(UNAVAILABLE)?;
            let handle =
                tokio::runtime::Handle::try_current().map_err(|_| "monitor runtime unavailable")?;
            if handle.runtime_flavor() != tokio::runtime::RuntimeFlavor::MultiThread {
                return Err("monitor execution requires a multi-thread Tokio runtime".into());
            }
            tokio::task::block_in_place(|| {
                handle.block_on(control.resume_as_owner(
                    self.session.as_str(),
                    snapshot.workflow_id.as_str(),
                    &owner,
                ))
            })
            .map_err(|_| "monitor forced resume failed".to_owned())?;
        }
        Ok(())
    }
    fn reserve_restart(&self, epoch: u64, limit: u32) -> Result<bool, String> {
        let epoch = i64::try_from(epoch).map_err(|e| e.to_string())?;
        self.store
            .reserve_monitor_restart(&self.session, epoch, limit)
            .map_err(|e| e.to_string())
    }
    fn cancel_and_drain(&self, epoch: u64) -> Result<(), String> {
        let epoch = i64::try_from(epoch).map_err(|e| e.to_string())?;
        let (owner, header): (String, String) = self.store.transaction(|tx| {
            tx.connection().query_row(
                "SELECT o.owner,s.header_json FROM workflow_execution_owners o JOIN workflow_runtime_snapshots s ON s.session_id=o.session_id JOIN workflow_monitor_authority a ON a.session_id=o.session_id WHERE o.session_id=?1 AND a.epoch=?2 AND a.active=1",
                params![self.session.as_str(), epoch], |row| Ok((row.get(0)?, row.get(1)?)),
            ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        }).map_err(|e| e.to_string())?;
        let snapshot: noko_session::SessionSnapshot =
            serde_json::from_str(&header).map_err(|e| e.to_string())?;
        let control = self.control.as_ref().ok_or(UNAVAILABLE)?;
        let handle =
            tokio::runtime::Handle::try_current().map_err(|_| "monitor runtime unavailable")?;
        if handle.runtime_flavor() != tokio::runtime::RuntimeFlavor::MultiThread {
            return Err("monitor execution requires a multi-thread Tokio runtime".into());
        }
        let stopped = tokio::task::block_in_place(|| {
            handle.block_on(async {
                tokio::time::timeout(
                    self.drain_timeout,
                    async {
                        control.stop_as_owner(self.session.as_str(), snapshot.workflow_id.as_str(), &owner)
                            .await.map_err(|_| "session undrained: stop failed".to_owned())?;
                        loop {
                            let terminal = self.store.transaction(|tx| {
                                tx.connection().query_row(
                                    "SELECT s.header_json FROM workflow_runtime_snapshots s JOIN workflow_monitor_authority a ON a.session_id=s.session_id WHERE s.session_id=?1 AND a.epoch=?2 AND a.active=1",
                                    params![self.session.as_str(), epoch], |row| row.get::<_, String>(0),
                                ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
                            }).map_err(|e| e.to_string())?;
                            let terminal: noko_session::SessionSnapshot = serde_json::from_str(&terminal).map_err(|e| e.to_string())?;
                            if terminal.status.is_terminal() {
                                return self.store.record_monitor_drain(&self.session, epoch).map_err(|e| e.to_string());
                            }
                            tokio::time::sleep(self.drain_poll).await;
                        }
                    },
                )
                .await
            })
        });
        match stopped {
            Err(_) => Err("session undrained: stop timed out".into()),
            Ok(result) => result,
        }
    }
    fn handover(&self, epoch: u64) -> Result<String, String> {
        let epoch = i64::try_from(epoch).map_err(|e| e.to_string())?;
        let header: String = self.store.transaction(|tx| {
            tx.connection().query_row(
                "SELECT s.header_json FROM workflow_runtime_snapshots s JOIN workflow_monitor_authority a ON a.session_id=s.session_id WHERE a.session_id=?1 AND a.epoch=?2 AND a.active=1",
                params![self.session.as_str(), epoch], |row| row.get(0),
            ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        }).map_err(|e| e.to_string())?;
        let snapshot: noko_session::SessionSnapshot =
            serde_json::from_str(&header).map_err(|e| e.to_string())?;
        if !snapshot.status.is_terminal() {
            return Err("handover requires terminal predecessor".into());
        }
        self.redactor
            .scrub_json_response(&header)
            .map_err(|_| "handover redaction failed".into())
    }
    fn restart(&self, epoch: u64, handover: &str) -> Result<(), String> {
        let epoch = i64::try_from(epoch).map_err(|e| e.to_string())?;
        let scrubbed = self
            .redactor
            .scrub_json_response(handover)
            .map_err(|_| "handover redaction failed")?;
        if scrubbed != handover {
            return Err("handover was not redacted".into());
        }
        let (owner, header): (String, String) = self.store.transaction(|tx| {
            tx.connection().query_row(
                "SELECT o.owner,s.header_json FROM workflow_execution_owners o JOIN workflow_runtime_snapshots s ON s.session_id=o.session_id JOIN workflow_monitor_authority a ON a.session_id=o.session_id JOIN workflow_monitor_drains d ON d.session_id=a.session_id AND d.epoch=a.epoch AND d.snapshot_header=s.header_json WHERE o.session_id=?1 AND a.epoch=?2 AND a.active=1",
                params![self.session.as_str(), epoch], |row| Ok((row.get(0)?, row.get(1)?)),
            ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        }).map_err(|e| e.to_string())?;
        let snapshot: noko_session::SessionSnapshot =
            serde_json::from_str(&header).map_err(|e| e.to_string())?;
        if !snapshot.status.is_terminal() {
            return Err("restart requires terminal predecessor".into());
        }
        let step = snapshot
            .current_step_id
            .ok_or("session has no current step")?;
        let control = self.control.as_ref().ok_or(UNAVAILABLE)?;
        let handle =
            tokio::runtime::Handle::try_current().map_err(|_| "monitor runtime unavailable")?;
        if handle.runtime_flavor() != tokio::runtime::RuntimeFlavor::MultiThread {
            return Err("monitor execution requires a multi-thread Tokio runtime".into());
        }
        tokio::task::block_in_place(|| {
            handle.block_on(control.restart_as_owner(
                self.session.as_str(),
                snapshot.workflow_id.as_str(),
                step.as_str(),
                &owner,
                epoch,
                scrubbed,
            ))
        })
        .map(|_| ())
        .map_err(|_| "monitor successor launch failed".into())
    }
    fn escalate(&self, epoch: u64) -> Result<(), String> {
        let epoch = i64::try_from(epoch).map_err(|e| e.to_string())?;
        if self
            .store
            .record_monitor_escalation(
                &self.session,
                epoch,
                "monitor observation or recovery failed",
            )
            .map_err(|e| e.to_string())?
        {
            Ok(())
        } else {
            Err("stale monitor authority".into())
        }
    }
    fn detach(&self, epoch: u64) -> Result<(), String> {
        let epoch = i64::try_from(epoch).map_err(|e| e.to_string())?;
        if self
            .store
            .release_monitor(&self.session, epoch)
            .map_err(|e| e.to_string())?
        {
            Ok(())
        } else {
            Err("stale monitor authority".into())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_session::{
        ExecutionId, ExecutionStatus, SessionSnapshot, SessionStatus, StepExecution,
    };
    use noko_workflow::model::{NodeId, StepId};

    #[test]
    fn sqlite_authority_fences_attachments_and_preserves_restart_count() {
        let root = tempfile::tempdir().unwrap();
        let canonical_root = root.path().canonicalize().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&canonical_root).unwrap(),
        ));
        let id = SessionId::new("synthetic").unwrap();
        let now = chrono::Utc::now();
        store
            .create_owned_snapshot(
                &SessionSnapshot {
                    session_id: id.clone(),
                    root_session_id: id.clone(),
                    parent_session_id: None,
                    workflow_id: noko_workflow::model::WorkflowId::new("workflow").unwrap(),
                    status: SessionStatus::Running,
                    failure_kind: None,
                    current_step_id: Some(StepId::new("step").unwrap()),
                    created_at: now,
                    updated_at: now,
                    executions: vec![StepExecution {
                        execution_id: ExecutionId::new("execution").unwrap(),
                        step_id: StepId::new("step").unwrap(),
                        node_id: NodeId::new("node").unwrap(),
                        attempt: 1,
                        status: ExecutionStatus::Running,
                        failure_kind: None,
                        failure_reason: None,
                        input_snapshot: serde_json::json!({}),
                        accepted_output: None,
                        output_digest: None,
                        started_at: now,
                        completed_at: None,
                        tokens: 0,
                        cost: 0,
                        duration_ms: 0,
                        backend: None,
                        metadata: serde_json::json!({}),
                    }],
                    messages: vec![],
                    variables: serde_json::json!({}),
                    recovery_lineage: None,
                    metadata: serde_json::json!({}),
                },
                "owner",
                "workflow",
            )
            .unwrap();
        let target = SessionMonitorTarget::new(store, id, noko_redact::Redactor::new(), None);
        let first = target.attach().unwrap();
        assert_eq!(target.observe(first).unwrap(), Observation::Healthy);
        assert_eq!(target.observe(first).unwrap(), Observation::Anomaly);
        assert_eq!(target.observe(first).unwrap(), Observation::StallExhausted);
        target.intervene(first).unwrap();
        assert_eq!(
            target
                .store
                .manager_messages(&target.session, "owner")
                .unwrap()
                .len(),
            1
        );
        assert!(target.handover(first).is_err());
        assert!(target.attach().is_err());
        assert!(target.reserve_restart(first, 1).unwrap());
        assert!(!target.reserve_restart(first, 1).unwrap());
        target.detach(first).unwrap();
        let second = target.attach().unwrap();
        assert!(second > first);
        assert!(target.observe(first).is_err());
        assert!(target.intervene(first).is_err());
        assert!(target.detach(first).is_err());
        assert!(target.cancel_and_drain(first).is_err());
        assert!(target.cancel_and_drain(second).is_err());
        assert!(!target.reserve_restart(second, 1).unwrap());
        target.escalate(second).unwrap();
        assert!(
            target
                .store
                .monitor_escalation_unchanged(&target.session)
                .unwrap()
        );
        assert!(target.escalate(first).is_err());
        let mut snapshot = target.store.load(&target.session).unwrap();
        snapshot.status = SessionStatus::Cancelled;
        snapshot.variables = serde_json::json!({"content": "synthetic-secret"});
        target.store.save(&snapshot).unwrap();
        // A terminal snapshot alone does not prove that the instance is fenced.
        assert!(target.restart(second, "{}").is_err());
        let mut redactor = noko_redact::Redactor::new();
        redactor.register_secret("synthetic-secret");
        let redacted =
            SessionMonitorTarget::new(target.store.clone(), target.session.clone(), redactor, None);
        let handover = redacted.handover(second).unwrap();
        assert!(!handover.contains("synthetic-secret"));
        assert!(redacted.handover(first).is_err());
        let mut invalid_redactor = noko_redact::Redactor::new();
        invalid_redactor.register_secret("REDACTED");
        snapshot.variables = serde_json::json!({"content": "REDACTED"});
        target.store.save(&snapshot).unwrap();
        let unsafe_target = SessionMonitorTarget::new(
            target.store.clone(),
            target.session.clone(),
            invalid_redactor,
            None,
        );
        assert_eq!(
            unsafe_target.handover(second).unwrap_err(),
            "handover redaction failed"
        );
        target.detach(second).unwrap();
    }
}
