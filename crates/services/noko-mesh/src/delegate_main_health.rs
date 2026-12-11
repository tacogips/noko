//! Inbound delegation signals and explicit heartbeat reconciliation.
use super::{
    MainDelegator, MainFenceEvent, MainFencePhase, check_sub_ingress, read_fence, remote_error,
    step_fence,
};
use crate::{
    ingress::{ConnPhase, MeshIngress, PeerBinding},
    rpc::{EscalateParams, EscalateResult, ProgressNotification, WireMethod},
};
use noko_orchestrator::{
    ids::{AttemptId, DroneId, EscalationRequestId},
    launcher::{DroneSignal, RemoteError},
    state::{DroneStore, EscalationKind, EscalationRecord, EscalationStatus},
};

/// Authenticated connection metadata supplied by the transport dispatch layer.
pub struct InboundSession<'a> {
    pub ingress: &'a MeshIngress,
    pub phase: &'a ConnPhase,
    pub binding: &'a PeerBinding,
}

impl InboundSession<'_> {
    pub(super) fn peer(&self, method: WireMethod, epoch: u64) -> Result<&str, RemoteError> {
        check_sub_ingress(self.ingress, method, epoch)
            .map_err(|_| remote_error("ingress rejected"))?;
        match self.phase {
            ConnPhase::Ready {
                version,
                peer_env,
                peer_bot,
                peer_epoch,
            } if *version == 2
                && peer_env == &self.binding.env_id
                && self.binding.active_bot.as_ref() == Some(peer_bot)
                && *peer_epoch == self.binding.known_epoch
                && *peer_epoch == epoch =>
            {
                Ok(peer_env)
            }
            _ => Err(remote_error("stale or unready session")),
        }
    }
}

impl MainDelegator {
    fn inbound_task(
        &self,
        peer: &str,
        task: &str,
        attempt: u64,
    ) -> Result<(DroneId, AttemptId), RemoteError> {
        let id: crate::ids::MeshTaskId = task.parse().map_err(|_| remote_error("invalid task"))?;
        if id.origin != self.origin {
            return Err(remote_error("task origin mismatch"));
        }
        let attempt_id =
            AttemptId::try_from(attempt).map_err(|_| remote_error("invalid attempt"))?;
        let fences = self
            .fences
            .lock()
            .map_err(|_| remote_error("fence unavailable"))?;
        let phase = fences
            .get(task)
            .map_err(|_| remote_error("fence read failed"))?
            .phase;
        if !matches!(phase, MainFencePhase::Active(ref node, current) if node == peer && current == attempt)
        {
            return Err(remote_error("inactive attempt"));
        }
        Ok((id.drone, attempt_id))
    }

    /// Validate non-authoritative progress and return it for supervisor delivery.
    pub fn inbound_progress(
        &self,
        session: &InboundSession<'_>,
        msg: &ProgressNotification,
    ) -> Result<(DroneId, AttemptId, DroneSignal), RemoteError> {
        let peer = session.peer(WireMethod::DroneProgress, msg.epoch)?;
        let (drone, attempt) = self.inbound_task(peer, &msg.task_id, msg.attempt_id)?;
        let step = msg
            .payload
            .get("step")
            .and_then(serde_json::Value::as_str)
            .map(str::to_owned);
        let elapsed_ms = msg
            .payload
            .get("elapsed_ms")
            .and_then(serde_json::Value::as_u64)
            .ok_or_else(|| remote_error("invalid progress"))?;
        Ok((
            drone,
            attempt,
            DroneSignal::Progress {
                seq: msg.seq,
                step,
                elapsed_ms,
            },
        ))
    }

    /// Persist an active attempt's escalation before acknowledging it.
    /// The boolean indicates whether the caller should notify its supervisor.
    pub fn inbound_escalation(
        &self,
        session: &InboundSession<'_>,
        msg: &EscalateParams,
        store: &DroneStore,
    ) -> Result<(EscalateResult, bool), RemoteError> {
        let peer = session.peer(WireMethod::DroneEscalate, msg.epoch)?;
        let (drone, attempt) = self.inbound_task(peer, &msg.task_id, msg.attempt_id)?;
        let request_id: EscalationRequestId = msg
            .request_id
            .parse()
            .map_err(|_| remote_error("invalid request"))?;
        let kind: EscalationKind = serde_json::from_value(msg.kind.clone())
            .map_err(|_| remote_error("invalid escalation"))?;
        if !matches!(
            kind,
            EscalationKind::Question { .. } | EscalationKind::Permission { .. }
        ) {
            return Err(remote_error("invalid remote escalation"));
        }
        if store
            .get_escalation(drone, attempt, &request_id)
            .map_err(|_| remote_error("escalation lookup failed"))?
            .is_some()
        {
            return Ok((EscalateResult::Received, false));
        }
        let record = EscalationRecord {
            drone,
            attempt,
            request_id,
            kind,
            status: EscalationStatus::Pending,
        };
        if store.create_escalation(&record).is_err() {
            let existing = store
                .get_escalation(drone, attempt, &record.request_id)
                .map_err(|_| remote_error("escalation lookup failed"))?;
            if existing.is_none() {
                return Err(remote_error("escalation persistence failed"));
            }
            return Ok((EscalateResult::Received, false));
        }
        Ok((EscalateResult::Received, true))
    }
}

/// Signals include their drone and attempt so the caller can route them to a supervisor.
pub type HealthSignal = (DroneId, AttemptId, DroneSignal);

impl MainDelegator {
    fn active_on_node(&self, node: &str) -> Result<Vec<(String, DroneId, AttemptId)>, RemoteError> {
        let fences = self
            .fences
            .lock()
            .map_err(|_| remote_error("fence unavailable"))?;
        let mut statement = fences.db.connection().prepare(
            "SELECT task_id, attempt_id FROM main_fences WHERE node=?1 AND phase IN ('pending_ack','active','cancelling')"
        ).map_err(|_| remote_error("fence read failed"))?;
        let rows = statement
            .query_map([node], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
            })
            .map_err(|_| remote_error("fence read failed"))?;
        let mut result = Vec::new();
        for row in rows {
            let (task, attempt) = row.map_err(|_| remote_error("fence read failed"))?;
            let id: crate::ids::MeshTaskId =
                task.parse().map_err(|_| remote_error("invalid task"))?;
            if id.origin != self.origin {
                continue;
            }
            let attempt = u64::try_from(attempt).map_err(|_| remote_error("invalid attempt"))?;
            let attempt =
                AttemptId::try_from(attempt).map_err(|_| remote_error("invalid attempt"))?;
            result.push((task, id.drone, attempt));
        }
        Ok(result)
    }

    /// Persist pending disconnect escalations to the drone store, including after restart.
    pub fn replay_node_escalations(
        &self,
        store: &DroneStore,
    ) -> Result<Vec<HealthSignal>, RemoteError> {
        let fences = self
            .fences
            .lock()
            .map_err(|_| remote_error("health unavailable"))?;
        let c = fences.db.connection();
        let mut statement = c.prepare("SELECT node,task_id,attempt_id FROM main_node_escalations ORDER BY node,task_id,attempt_id")
            .map_err(|_| remote_error("health persistence failed"))?;
        let rows = statement
            .query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, i64>(2)?,
                ))
            })
            .map_err(|_| remote_error("health persistence failed"))?;
        let mut signals = Vec::new();
        for row in rows {
            let (node, task, raw_attempt) =
                row.map_err(|_| remote_error("health persistence failed"))?;
            let id: crate::ids::MeshTaskId =
                task.parse().map_err(|_| remote_error("invalid task"))?;
            if id.origin != self.origin {
                continue;
            }
            let attempt = AttemptId::try_from(
                u64::try_from(raw_attempt).map_err(|_| remote_error("invalid attempt"))?,
            )
            .map_err(|_| remote_error("invalid attempt"))?;
            let request_id = format!("node-disconnected-{node}-{attempt}")
                .parse()
                .map_err(|_| remote_error("invalid request"))?;
            let kind = EscalationKind::NodeDisconnected { node: node.clone() };
            if store
                .get_escalation(id.drone, attempt, &request_id)
                .map_err(|_| remote_error("escalation lookup failed"))?
                .is_none()
            {
                store
                    .create_escalation(&EscalationRecord {
                        drone: id.drone,
                        attempt,
                        request_id: request_id.clone(),
                        kind: kind.clone(),
                        status: EscalationStatus::Pending,
                    })
                    .map_err(|_| remote_error("escalation persistence failed"))?;
                signals.push((
                    id.drone,
                    attempt,
                    DroneSignal::Escalation { request_id, kind },
                ));
            }
            c.execute(
                "DELETE FROM main_node_escalations WHERE node=?1 AND task_id=?2 AND attempt_id=?3",
                rusqlite::params![node, task, raw_attempt],
            )
            .map_err(|_| remote_error("health persistence failed"))?;
        }
        Ok(signals)
    }

    /// Mark the node offline using an injected millisecond clock reading.
    pub fn node_offline(&self, node: &str, now_ms: i64) -> Result<Vec<HealthSignal>, RemoteError> {
        let active = self.active_on_node(node)?;
        {
            let mut fences = self
                .fences
                .lock()
                .map_err(|_| remote_error("health unavailable"))?;
            let inserted = fences.db.with_transaction(rusqlite::TransactionBehavior::Immediate, |tx| {
                let c = tx.connection();
                let changed = c.execute(
                    "INSERT INTO main_node_health(node,disconnected_at,grace_emitted,connected) VALUES(?1,?2,0,0) ON CONFLICT(node) DO UPDATE SET disconnected_at=excluded.disconnected_at,connected=0 WHERE connected=1",
                    rusqlite::params![node, now_ms],
                )?;
                if changed != 0 {
                    for (task, _, attempt) in &active {
                        c.execute("INSERT OR IGNORE INTO main_node_escalations VALUES (?1,?2,?3)", rusqlite::params![node, task, i64::try_from(u64::from(*attempt)).map_err(|_| rusqlite::Error::InvalidQuery)?])?;
                    }
                }
                Ok::<_, noko_sqlitex::SqlitexError>(changed != 0)
            }).map_err(|_| remote_error("health persistence failed"))?;
            if !inserted {
                return Ok(Vec::new());
            }
        }
        let mut signals = Vec::new();
        for (_, drone, attempt) in active {
            let request_id = format!("node-disconnected-{node}-{attempt}")
                .parse()
                .map_err(|_| remote_error("invalid request"))?;
            signals.push((
                drone,
                attempt,
                DroneSignal::Escalation {
                    request_id,
                    kind: EscalationKind::NodeDisconnected {
                        node: node.to_owned(),
                    },
                },
            ));
            signals.push((
                drone,
                attempt,
                DroneSignal::Event(noko_orchestrator::state::DroneEvent::NodeLost),
            ));
        }
        Ok(signals)
    }

    /// Emit failure after fifteen minutes while retaining the executor fence.
    pub fn node_grace_expired(
        &self,
        node: &str,
        now_ms: i64,
    ) -> Result<Vec<HealthSignal>, RemoteError> {
        let active = self.active_on_node(node)?;
        {
            let fences = self
                .fences
                .lock()
                .map_err(|_| remote_error("health unavailable"))?;
            let changed = fences.db.connection().execute(
                "UPDATE main_node_health SET grace_emitted=1 WHERE node=?1 AND connected=0 AND grace_emitted=0 AND disconnected_at<=?2",
                rusqlite::params![node, now_ms.saturating_sub(15 * 60 * 1000)],
            ).map_err(|_| remote_error("health persistence failed"))?;
            if changed == 0 {
                return Ok(Vec::new());
            }
        }
        for (task, _, _) in &active {
            self.scheduler
                .release(node, task)
                .map_err(|_| remote_error("reservation release failed"))?;
        }
        Ok(active
            .into_iter()
            .map(|(_, drone, attempt)| {
                (
                    drone,
                    attempt,
                    DroneSignal::Event(noko_orchestrator::state::DroneEvent::FailError),
                )
            })
            .collect())
    }

    /// Mark the transport connected while retaining unreconciled outage state.
    pub fn node_connection_restored(&self, node: &str) -> Result<(), RemoteError> {
        let fences = self
            .fences
            .lock()
            .map_err(|_| remote_error("health unavailable"))?;
        fences
            .db
            .connection()
            .execute(
                "UPDATE main_node_health SET connected=1 WHERE node=?1",
                [node],
            )
            .map_err(|_| remote_error("health persistence failed"))?;
        Ok(())
    }

    /// Reconcile telemetry and durably cancel remote executions no longer fenced here.
    pub fn node_reconnected(
        &self,
        node: &str,
        active_tasks: &[crate::rpc::ActiveTask],
    ) -> Result<Vec<HealthSignal>, RemoteError> {
        let expired = {
            let fences = self
                .fences
                .lock()
                .map_err(|_| remote_error("health unavailable"))?;
            fences
                .db
                .connection()
                .query_row(
                    "SELECT grace_emitted FROM main_node_health WHERE node=?1",
                    [node],
                    |row| row.get::<_, i64>(0),
                )
                .unwrap_or(0)
                != 0
        };
        let active = self.active_on_node(node)?;
        let mut fences = self
            .fences
            .lock()
            .map_err(|_| remote_error("fence unavailable"))?;
        let mut signals = Vec::new();
        fences.db.with_transaction(rusqlite::TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            if expired {
                for (task, _, attempt) in &active {
                    let mut state = read_fence(c, task)?;
                    step_fence(&mut state, MainFenceEvent::RequestCancel)?;
                    if state.phase != MainFencePhase::Cancelling(node.to_owned(), u64::from(*attempt)) {
                        return Err(rusqlite::Error::InvalidQuery.into());
                    }
                    let count: i64 = c.query_row("SELECT COUNT(*) FROM outbox WHERE target_env=?1", [node], |r| r.get(0))?;
                    let exists: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM outbox WHERE target_env=?1 AND task_id=?2 AND attempt_id=?3 AND op='drone_cancel' AND request_id='')", rusqlite::params![node, task, u64::from(*attempt).to_string()], |r| r.get(0))?;
                    if !exists && count >= crate::outbox::DEFAULT_MAX_SIZE as i64 { return Err(rusqlite::Error::InvalidQuery.into()); }
                    c.execute("INSERT OR IGNORE INTO outbox VALUES (?1,?2,?3,'drone_cancel','','{}',0,?4,0,0)", rusqlite::params![node, task, u64::from(*attempt).to_string(), crate::outbox::DEFAULT_MAX_ATTEMPTS])?;
                    c.execute("UPDATE main_fences SET phase='cancelling' WHERE task_id=?1 AND node=?2 AND attempt_id=?3", rusqlite::params![task, node, i64::try_from(u64::from(*attempt)).map_err(|_| rusqlite::Error::InvalidQuery)?])?;
                }
            }
            for remote in active_tasks {
                let Ok(id) = remote.task_id.parse::<crate::ids::MeshTaskId>() else { continue; };
                if id.origin != self.origin { continue; }
                if let Some((_, drone, attempt)) = active.iter().find(|(task, _, attempt)| task == &remote.task_id && u64::from(*attempt) == remote.attempt_id) {
                    if !expired { signals.push((*drone, *attempt, DroneSignal::Event(noko_orchestrator::state::DroneEvent::NodeReconnected))); }
                } else {
                    let count: i64 = c.query_row("SELECT COUNT(*) FROM outbox WHERE target_env=?1", [node], |r| r.get(0))?;
                    if count >= crate::outbox::DEFAULT_MAX_SIZE as i64 { return Err(rusqlite::Error::InvalidQuery.into()); }
                    c.execute("INSERT OR IGNORE INTO outbox VALUES (?1,?2,?3,'drone_cancel','','{}',0,?4,0,0)", rusqlite::params![node, remote.task_id, remote.attempt_id.to_string(), crate::outbox::DEFAULT_MAX_ATTEMPTS])?;
                }
            }
            c.execute("DELETE FROM main_node_health WHERE node=?1", [node])?;
            Ok::<_, noko_sqlitex::SqlitexError>(())
        }).map_err(|_| remote_error("reconciliation failed"))?;
        drop(fences);
        Ok(signals)
    }
}
