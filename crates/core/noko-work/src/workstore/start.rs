//! Transaction-scoped admission of Work Start and authorized full reruns.
use chrono::{DateTime, TimeDelta, Utc};
use noko_session::model::{SessionSnapshot, SessionStatus};
use noko_sqlitex::turso::{OptionalExtension, params};
use noko_store_sqlite::{Tx, attempt_proof};
use serde_json::json;

use super::{TransitionError, launch, lease, terminal_policy, transition::*};
use crate::{
    attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
    enums::{AttemptState, LaunchPhase, TaskState},
    ids::{AttemptId, DecisionId, TaskId},
    model::TaskPlan,
    placement::resolver::{self, Host, Requirement},
    records::{Decision, DecisionKind, DecisionProducer},
};

/// Trusted host inputs for a first start. Placement is selected by the host before calling.
pub struct StartInput<'a> {
    pub task_id: &'a TaskId,
    pub expected_version: u64,
    pub attempt_id: &'a AttemptId,
    pub decision_id: &'a DecisionId,
    pub snapshot: &'a SessionSnapshot,
    /// Exact host-validated authored workflow and node payloads to execute.
    pub workflow_evidence: &'a serde_json::Value,
    pub owner: &'a str,
    pub local_host: &'a Host,
    pub workers: &'a [Host],
    pub requirements: &'a [Requirement],
    pub placement_maximum_age_ms: i64,
    pub claim_generation: &'a str,
    pub launch_token: &'a [u8],
    pub lease_credential: &'a [u8],
    pub now: DateTime<Utc>,
}

/// Apply a human-authorized full rerun to the latest reconciled attempt.
/// The caller authenticates the human and owns an immediate transaction.
/// The exact task version and all cited evidence are checked before any write.
pub fn apply_human_full_rerun(
    tx: &Tx<'_>,
    expected_version: u64,
    decision: &Decision,
) -> Result<(), TransitionError> {
    atomic(tx, || {
        let conn = tx.connection();
        let mut task = load_task(conn, decision.task_id.as_str())?;
        if task.version != expected_version
            || task.state != TaskState::NeedsDecision
            || decision.producer != DecisionProducer::Human
            || !matches!(decision.kind, DecisionKind::Rerun { from_step_id: None })
        {
            return Err(TransitionError::Conflict);
        }
        let attempt_id = decision
            .attempt_id
            .as_ref()
            .ok_or(TransitionError::Conflict)?;
        let attempt = load_attempt(conn, attempt_id.as_str())?;
        let latest: bool = conn.query_row(
            "SELECT NOT EXISTS(SELECT 1 FROM work_attempts WHERE task_id=?1 AND ((generation>=?2 AND attempt_id<>?4) OR state IN ('prepared','running'))) AND NOT EXISTS(SELECT 1 FROM work_leases l JOIN work_attempts a ON a.session_id=l.session_id WHERE a.task_id=?1 AND l.state='active') AND NOT EXISTS(SELECT 1 FROM work_pending_reservations WHERE task_id=?1 AND consumed=0) AND NOT EXISTS(SELECT 1 FROM work_cancellations WHERE session_id=?3 AND (pending!=0 OR pending_handover!=0))",
            params![task.id.as_str(), num(attempt.generation)?, attempt.session_id, attempt.id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
        ).map_err(backend)?;
        if !latest
            || attempt.task_id != task.id
            || attempt.state != AttemptState::Reconciled
            || attempt.superseded_by_fence != Some(task.fence)
        {
            return Err(TransitionError::Conflict);
        }
        let mut seen = std::collections::BTreeSet::new();
        for evidence in &decision.caused_by {
            let exists: bool = conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM work_evidence WHERE id=?1 AND task_id=?2 AND session_id=?3)",
                params![evidence.as_str(), task.id.as_str(), attempt.session_id], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(backend)?;
            if !exists || !seen.insert(evidence.as_str()) {
                return Err(TransitionError::Conflict);
            }
        }
        let projection = crate::decide::applier::apply_decision(
            decision,
            &task,
            Some(&attempt),
            &crate::decide::completion::CompletionVerdict::Satisfied,
        )
        .map_err(|_| TransitionError::Conflict)?;
        conn.execute(
            "INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
            params![
                decision.id.as_str(),
                task.id.as_str(),
                attempt.session_id,
                serde_json::to_string(decision).map_err(backend)?
            ],
        )
        .map_err(backend)?;
        let application = json!({"attemptId":attempt.id.as_str(),"taskId":task.id.as_str(),"fromVersion":task.version,"toVersion":advance(task.version)?});
        conn.execute(
            "INSERT INTO work_decision_applications(decision_id,payload_json) VALUES(?1,?2)",
            params![decision.id.as_str(), application.to_string()],
        )
        .map_err(backend)?;
        let (version, fence) = (task.version, task.fence);
        task.version = advance(version)?;
        task.state = projection.state;
        update_task(conn, &task, version, fence)
    })
}

/// Apply a human terminal decision to the latest reconciled attempt.
/// Acceptance is admitted only when all recorded completion requirements are met.
pub fn apply_human_terminal_decision(
    tx: &Tx<'_>,
    expected_version: u64,
    decision: &Decision,
) -> Result<(), TransitionError> {
    atomic(tx, || {
        let conn = tx.connection();
        let mut task = load_task(conn, decision.task_id.as_str())?;
        if task.version != expected_version
            || task.state != TaskState::NeedsDecision
            || decision.producer != DecisionProducer::Human
            || !matches!(
                decision.kind,
                DecisionKind::Accept | DecisionKind::Reject { .. }
            )
        {
            return Err(TransitionError::Conflict);
        }
        let attempt = load_attempt(
            conn,
            decision
                .attempt_id
                .as_ref()
                .ok_or(TransitionError::Conflict)?
                .as_str(),
        )?;
        let latest: bool = conn.query_row(
            "SELECT NOT EXISTS(SELECT 1 FROM work_attempts WHERE task_id=?1 AND ((generation>=?2 AND attempt_id<>?3) OR state IN ('prepared','running'))) AND NOT EXISTS(SELECT 1 FROM work_leases l JOIN work_attempts a ON a.session_id=l.session_id WHERE a.task_id=?1 AND l.state='active') AND NOT EXISTS(SELECT 1 FROM work_pending_reservations WHERE task_id=?1 AND consumed=0) AND NOT EXISTS(SELECT 1 FROM work_cancellations WHERE session_id=?4 AND (pending!=0 OR pending_handover!=0))",
            params![task.id.as_str(), num(attempt.generation)?, attempt.id.as_str(), attempt.session_id], |r| r.get::<_, i64>(0).map(|v| v != 0),
        ).map_err(backend)?;
        if !latest
            || attempt.task_id != task.id
            || attempt.state != AttemptState::Reconciled
            || attempt.superseded_by_fence != Some(task.fence)
        {
            return Err(TransitionError::Conflict);
        }
        let mut seen = std::collections::BTreeSet::new();
        for evidence in &decision.caused_by {
            let exists: bool = conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM work_evidence WHERE id=?1 AND task_id=?2 AND session_id=?3)",
                params![evidence.as_str(), task.id.as_str(), attempt.session_id], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(backend)?;
            if !exists || !seen.insert(evidence.as_str()) {
                return Err(TransitionError::Conflict);
            }
        }
        let recorded = terminal_policy::recorded(tx, &task, &attempt)?;
        if matches!(decision.kind, DecisionKind::Accept) {
            let session_id =
                noko_session::SessionId::new(attempt.session_id.clone()).map_err(backend)?;
            let snapshot = noko_store_sqlite::session::load(tx, &session_id).map_err(backend)?;
            if !terminal_policy::guard_evidence(tx, &task, &attempt, &snapshot, &recorded)?
                .is_clear()
            {
                return Err(TransitionError::Conflict);
            }
        }
        let completion = attempt
            .outcome
            .as_ref()
            .map(|outcome| {
                crate::decide::completion::evaluate_completion(
                    &task.completion,
                    outcome,
                    &recorded.ledger,
                )
            })
            .unwrap_or(crate::decide::completion::CompletionVerdict::Unmet(vec![]));
        let projection =
            crate::decide::applier::apply_decision(decision, &task, Some(&attempt), &completion)
                .map_err(|_| TransitionError::Conflict)?;
        conn.execute(
            "INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
            params![
                decision.id.as_str(),
                task.id.as_str(),
                attempt.session_id,
                serde_json::to_string(decision).map_err(backend)?
            ],
        )
        .map_err(backend)?;
        let application = json!({"attemptId":attempt.id.as_str(),"taskId":task.id.as_str(),"fromVersion":task.version,"toVersion":advance(task.version)?});
        conn.execute(
            "INSERT INTO work_decision_applications(decision_id,payload_json) VALUES(?1,?2)",
            params![decision.id.as_str(), application.to_string()],
        )
        .map_err(backend)?;
        let (version, fence) = (task.version, task.fence);
        task.version = advance(version)?;
        task.state = projection.state;
        update_task(conn, &task, version, fence)
    })
}

/// Reserve and launch an attempt and create its exact claimed session atomically.
/// Repeats currently require a persisted full-rerun decision; other entries fail closed.
pub fn reserve_and_admit(tx: &Tx<'_>, input: StartInput<'_>) -> Result<Attempt, TransitionError> {
    atomic(tx, || {
        if input.owner.trim().is_empty()
            || input.claim_generation.is_empty()
            || input
                .workflow_evidence
                .get("workflow")
                .and_then(|v| v.get("id"))
                .and_then(serde_json::Value::as_str)
                != Some(input.snapshot.workflow_id.as_str())
            || !input
                .workflow_evidence
                .get("payloads")
                .is_some_and(serde_json::Value::is_object)
            || input.launch_token.len() < 32
            || input.lease_credential.len() < 32
            || input.snapshot.status != SessionStatus::Created
            || !input.snapshot.executions.is_empty()
            || input.snapshot.parent_session_id.is_some()
            || input.snapshot.root_session_id != input.snapshot.session_id
        {
            return Err(TransitionError::InvalidInput);
        }
        let assignments = resolver::resolve(
            input.local_host,
            input.workers,
            input.requirements,
            input.now.timestamp_millis(),
            input.placement_maximum_age_ms,
        )
        .map_err(|_| TransitionError::Conflict)?;
        let host_id = assignments
            .first()
            .map(|assignment| assignment.host_id.as_str())
            .filter(|host| !host.trim().is_empty())
            .ok_or(TransitionError::Conflict)?;
        if assignments
            .iter()
            .any(|assignment| assignment.host_id != host_id)
        {
            return Err(TransitionError::Conflict);
        }
        let conn = tx.connection();
        let mut task = load_task(conn, input.task_id.as_str())?;
        let workflow_ref = match &task.plan {
            Some(TaskPlan::Workflow { workflow }) if !workflow.name.is_empty() => workflow,
            _ => return Err(TransitionError::Conflict),
        };
        let workflow = &workflow_ref.name;
        if task.version != input.expected_version
            || !matches!(task.state, TaskState::Ready | TaskState::Scheduled)
            || workflow != input.snapshot.workflow_id.as_str()
        {
            return Err(TransitionError::Conflict);
        }
        let clear: bool = conn.query_row("SELECT NOT EXISTS(SELECT 1 FROM work_attempts WHERE task_id=?1 AND state IN ('prepared','running')) AND NOT EXISTS(SELECT 1 FROM work_pending_reservations WHERE task_id=?1 AND consumed=0) AND NOT EXISTS(SELECT 1 FROM work_leases l JOIN work_attempts a ON a.session_id=l.session_id WHERE a.task_id=?1 AND l.state='active')", params![task.id.as_str()], |r| r.get::<_, i64>(0).map(|v| v != 0)).map_err(backend)?;
        if !clear {
            return Err(TransitionError::Conflict);
        }
        let prior: Option<(String, i64, String)> = conn.query_row(
            "SELECT payload_json,generation,attempt_id FROM work_attempts WHERE task_id=?1 ORDER BY generation DESC LIMIT 1",
            params![task.id.as_str()], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        ).optional().map_err(backend)?;
        let (generation, entry, create_decision) = if let Some((
            payload,
            stored_generation,
            stored_id,
        )) = prior
        {
            // Scoped definitions require an externally established foreign pin, for which
            // this entry currently has no proof. Do not substitute a name comparison.
            if workflow_ref.scope.is_some()
                || workflow_ref.workflow_definition_dir.is_some()
                || task.state != TaskState::Scheduled
            {
                return Err(TransitionError::Conflict);
            }
            let previous: Attempt = serde_json::from_str(&payload).map_err(backend)?;
            if previous.task_id != task.id
                || previous.id.as_str() != stored_id
                || num(previous.generation)? != stored_generation
                || previous.state != AttemptState::Reconciled
                || previous.superseded_by_fence != Some(task.fence)
            {
                return Err(TransitionError::Conflict);
            }
            let latest: Option<(String, String, String)> = conn.query_row(
                "SELECT id,session_id,payload_json FROM work_decisions WHERE task_id=?1 ORDER BY rowid DESC LIMIT 1",
                params![task.id.as_str()], |row| Ok((row.get(0)?,row.get(1)?,row.get(2)?)),
            ).optional().map_err(backend)?;
            let (id, session, payload) = latest.ok_or(TransitionError::Conflict)?;
            let decision: Decision = serde_json::from_str(&payload).map_err(backend)?;
            if id != input.decision_id.as_str()
                || decision.id != *input.decision_id
                || decision.task_id != task.id
                || decision.attempt_id.as_ref() != Some(&previous.id)
                || session != previous.session_id
                || !matches!(decision.kind, DecisionKind::Rerun { from_step_id: None })
            {
                return Err(TransitionError::Conflict);
            }
            let applied: bool = conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM work_decision_applications WHERE decision_id=?1 AND json_extract(payload_json,'$.taskId')=?2 AND json_extract(payload_json,'$.attemptId')=?3 AND json_extract(payload_json,'$.toVersion')=?4)",
                params![decision.id.as_str(),task.id.as_str(),previous.id.as_str(),num(task.version)?], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(backend)?;
            if !applied {
                return Err(TransitionError::Conflict);
            }
            for evidence in &decision.caused_by {
                let exists: bool = conn.query_row(
                    "SELECT EXISTS(SELECT 1 FROM work_evidence WHERE id=?1 AND task_id=?2 AND session_id=?3)",
                    params![evidence.as_str(), task.id.as_str(), previous.session_id], |row| row.get::<_, i64>(0).map(|v| v != 0),
                ).map_err(backend)?;
                if !exists {
                    return Err(TransitionError::Conflict);
                }
            }
            let pinned: Option<Vec<u8>> = conn
                .query_row(
                    "SELECT admission_json FROM workflow_execution_admissions WHERE session_id=?1",
                    params![&previous.session_id],
                    |row| row.get(0),
                )
                .optional()
                .map_err(backend)?;
            let pin: serde_json::Value =
                serde_json::from_slice(&pinned.ok_or(TransitionError::Conflict)?)
                    .map_err(backend)?;
            if pin.get("kind").and_then(serde_json::Value::as_str) != Some("workStart")
                || pin.get("taskId").and_then(serde_json::Value::as_str) != Some(task.id.as_str())
                || pin.get("attemptId").and_then(serde_json::Value::as_str)
                    != Some(previous.id.as_str())
                || pin.get("sessionId").and_then(serde_json::Value::as_str)
                    != Some(previous.session_id.as_str())
                || pin
                    .get("attemptGeneration")
                    .and_then(serde_json::Value::as_u64)
                    != Some(previous.generation)
                || pin.get("workflowEvidence") != Some(input.workflow_evidence)
            {
                return Err(TransitionError::Conflict);
            }
            (
                advance(previous.generation)?,
                AttemptEntry::RerunFromStep { step_id: None },
                false,
            )
        } else {
            (1, AttemptEntry::Start, true)
        };
        for dep in &task.depends_on {
            if load_task(conn, dep.as_str())?.state != TaskState::Succeeded {
                return Err(TransitionError::Conflict);
            }
        }
        if let Some(budget) = &task.guard.budget {
            if let Some(limit) = budget.max_attempts {
                let used: i64 = conn
                    .query_row(
                        "SELECT count(*) FROM work_attempts WHERE task_id=?1",
                        params![task.id.as_str()],
                        |row| row.get(0),
                    )
                    .map_err(backend)?;
                if u64::try_from(used).map_err(backend)? >= limit {
                    return Err(TransitionError::Conflict);
                }
            }
            // Reuse terminal accounting over every settled predecessor. The new
            // created snapshot contributes zero; missing evidence fails closed.
            let candidate = Attempt {
                id: input.attempt_id.clone(),
                task_id: task.id.clone(),
                generation,
                session_id: input.snapshot.session_id.as_str().into(),
                entry: entry.clone(),
                lineage: None,
                isolation: None,
                state: AttemptState::Prepared,
                outcome: None,
                launch: None,
                judged_attempt_id: None,
                takeover_lineage: None,
                superseded_by_fence: None,
            };
            let guards = terminal_policy::guard_evidence(
                tx,
                &task,
                &candidate,
                input.snapshot,
                &terminal_policy::Recorded::default(),
            )?;
            if !guards.is_clear() {
                return Err(TransitionError::Conflict);
            }
        }
        let policy = task.guard.lease.clone().unwrap_or_default();
        let ttl = i64::try_from(policy.ttl_ms)
            .ok()
            .and_then(TimeDelta::try_milliseconds)
            .filter(|d| *d > TimeDelta::zero())
            .ok_or(TransitionError::Conflict)?;
        if policy.heartbeat_ms == 0 || policy.heartbeat_ms >= policy.ttl_ms {
            return Err(TransitionError::Conflict);
        }
        let expires = input
            .now
            .checked_add_signed(ttl)
            .ok_or(TransitionError::Conflict)?;
        let fence = advance(task.fence)?;
        let attempt = Attempt {
            id: input.attempt_id.clone(),
            task_id: task.id.clone(),
            generation,
            session_id: input.snapshot.session_id.as_str().into(),
            entry,
            lineage: None,
            isolation: None,
            state: AttemptState::Prepared,
            outcome: None,
            launch: Some(AttemptLaunchMetadata {
                phase: LaunchPhase::Reserved,
                token_digest: lease::credential_digest(input.launch_token),
                reserved_at: input.now,
                authorized_at: None,
                node_started_at: None,
                updated_at: input.now,
            }),
            judged_attempt_id: None,
            takeover_lineage: None,
            superseded_by_fence: None,
        };
        let decision = Decision {
            id: input.decision_id.clone(),
            task_id: task.id.clone(),
            attempt_id: Some(attempt.id.clone()),
            producer: DecisionProducer::System,
            kind: DecisionKind::Start,
            reason: "start".into(),
            caused_by: Vec::new(),
            created_at: input.now,
        };
        conn.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,launch_token_digest,payload_json) VALUES(?1,?2,?3,'prepared',?6,'reserved',?4,?5)", params![attempt.session_id, attempt.id.as_str(), task.id.as_str(), lease::credential_digest(input.launch_token), serde_json::to_string(&attempt).map_err(backend)?, num(generation)?]).map_err(backend)?;
        conn.execute("INSERT INTO work_leases(session_id,fence,state,credential_digest,expires_at) VALUES(?1,?2,'active',NULL,?3)", params![attempt.session_id,num(fence)?,expires.to_rfc3339()]).map_err(backend)?;
        if create_decision {
            conn.execute(
            "INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
            params![
                decision.id.as_str(),
                task.id.as_str(),
                attempt.session_id,
                serde_json::to_string(&decision).map_err(backend)?
            ],
        )
        .map_err(backend)?;
        }
        let placement = json!({"kind":"placement", "hostId":host_id});
        conn.execute(
            "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
            params![
                format!("evidence-placement-{}", attempt.id),
                task.id.as_str(),
                attempt.session_id,
                placement.to_string()
            ],
        )
        .map_err(backend)?;
        let (version, old_fence) = (task.version, task.fence);
        task.version = advance(version)?;
        task.fence = fence;
        task.state = TaskState::Running;
        update_task(conn, &task, version, old_fence)?;
        launch::authorize_launch_issuing_lease_credential(
            tx,
            &attempt.session_id,
            input.launch_token,
            input.lease_credential,
            input.now,
        )?;
        launch::mark_node_started(tx, &attempt.session_id, input.now)?;
        let admission = json!({"kind":"workStart", "taskId":task.id.as_str(), "attemptId":attempt.id.as_str(), "fence":fence, "hostId":host_id, "sessionId":attempt.session_id, "workflowId":workflow, "workflowEvidence":input.workflow_evidence, "attemptGeneration":attempt.generation, "claimGeneration":input.claim_generation, "leaseCredentialDigest":lease::credential_digest(input.lease_credential)});
        attempt_proof::create_claimed_in(
            tx,
            input.snapshot,
            input.owner,
            workflow,
            &admission,
            input.claim_generation,
        )
        .map_err(backend)?;
        load_attempt(conn, attempt.id.as_str())
    })
}

#[cfg(test)]
mod human_terminal_tests {
    use super::*;
    use crate::{enums::AttemptState, ids::IntentId, task::Task, workstore::schema};
    use noko_sqlitex::turso::TransactionBehavior;

    #[cfg(unix)]
    #[test]
    fn reject_checks_version_and_records_transition_atomically() {
        let dir = tempfile::tempdir().unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let root = dir.path().canonicalize().unwrap();
        let mut db = noko_store_sqlite::schema::open(&root).unwrap();
        let txn = db
            .connection_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .unwrap();
        let tx = Tx::new(&txn);
        schema::initialize(&tx, &root.join("runtime-message-log.sqlite")).unwrap();
        txn.execute("INSERT INTO work_intents VALUES('intent','{}')", [])
            .unwrap();
        let mut task = Task::new(
            TaskId::new("task").unwrap(),
            IntentId::new("intent").unwrap(),
            "title".into(),
            "instruction".into(),
        );
        task.state = TaskState::NeedsDecision;
        task.version = 3;
        task.fence = 2;
        txn.execute(
            "INSERT INTO work_tasks VALUES('task','intent',3,2,'needsDecision',?1)",
            params![serde_json::to_string(&task).unwrap()],
        )
        .unwrap();
        let attempt = Attempt {
            id: AttemptId::new("attempt").unwrap(),
            task_id: task.id.clone(),
            generation: 1,
            session_id: "session".into(),
            entry: AttemptEntry::Start,
            lineage: None,
            isolation: None,
            state: AttemptState::Reconciled,
            outcome: None,
            launch: None,
            judged_attempt_id: None,
            takeover_lineage: None,
            superseded_by_fence: Some(2),
        };
        txn.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,payload_json,superseded_by_fence) VALUES('session','attempt','task','reconciled',1,?1,2)", params![serde_json::to_string(&attempt).unwrap()]).unwrap();
        let decision = Decision {
            id: DecisionId::new("decision").unwrap(),
            task_id: task.id.clone(),
            attempt_id: Some(attempt.id),
            producer: DecisionProducer::Human,
            kind: DecisionKind::Reject {
                reason: "reject".into(),
            },
            reason: "human".into(),
            caused_by: vec![],
            created_at: Utc::now(),
        };
        assert!(apply_human_terminal_decision(&tx, 2, &decision).is_err());
        assert_eq!(
            txn.query_row("SELECT count(*) FROM work_decisions", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        apply_human_terminal_decision(&tx, 3, &decision).unwrap();
        assert_eq!(
            txn.query_row("SELECT state FROM work_tasks WHERE id='task'", [], |r| {
                r.get::<_, String>(0)
            })
            .unwrap(),
            "failed"
        );
        assert_eq!(
            txn.query_row("SELECT count(*) FROM work_decision_applications", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            1
        );
    }
}
